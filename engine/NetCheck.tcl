# NetCheck.tcl -- OrCAD Capture 22.1 net and off-page connector check
#
# Read-only: lists the common connectivity mistakes of the whole design so
# they can be fixed before review. Nothing in the design is changed.
#
#   * off-page connector names found on one page only
#   * net names that differ only in upper/lower case or "_" ("-" and "+" mark
#     polarity, e.g. INL+ / INL-, so they count)
#   * off-page names one character away from a connector on another page
#   * named nets with a single pin, wires that lead nowhere
#   * net names with no pins
#   * (optional) unconnected pins not marked no-connect
#   * (optional) nets on several pages joined by name only
#
# Started from Tools > Net Check... or the Command Window: ::netcheck::show
# Loaded by capAutoLoad/zzNetCheckInit.tcl (source -encoding utf-8).

namespace eval ::netcheck {
    variable version 1.0
    variable home [file dirname [file normalize [info script]]]
    # check selection (dialog)
    variable on
    array set on {offpage 1 similar 1 typo 1 single 1 dangling 1 empty 1 unconnected 0 byname 0}
    variable labels
    array set labels {
        offpage     "Off-page 只出現在一頁"
        similar     "名稱只差大小寫或底線 _"
        typo        "疑似打錯字的 off-page"
        single      "只接一個腳位的網路"
        dangling    "沒接到任何東西的線"
        empty       "沒有腳位的網路名稱"
        unconnected "未接也未標 NC 的腳位"
        byname      "跨頁只靠名稱相連的網路"
    }
    variable order {offpage similar typo single dangling empty unconnected byname}
    variable findings {}
    variable design ""
    variable pageSch
    array set pageSch {}
}

# ------------------------------------------------------------------ helpers

proc ::netcheck::cstr {obj method args} {
    set c [DboTclHelper_sMakeCString]
    $obj $method {*}$args $c
    return [DboTclHelper_sGetConstCharPtr $c]
}

proc ::netcheck::netname {obj st} {
    if {[catch {set n [$obj GetNet $st]}] || $n == "NULL"} { return "" }
    return [cstr $n GetNetName]
}

proc ::netcheck::is_auto {name} { return [regexp {^N\d{3,}$} $name] }

proc ::netcheck::key {page name} {
    if {[is_auto $name]} { return "${page}::$name" }
    return $name
}

proc ::netcheck::log {msg} {
    catch {DboState_WriteToSessionLog [DboTclHelper_sMakeCString "NetCheck: $msg"]}
}

proc ::netcheck::pintext {ref num name} {
    if {$name ne "" && $name ne $num && ![string is integer -strict $name]} { return "${ref}.${num}(${name})" }
    return "$ref.$num"
}

# True when a and b differ by one inserted, deleted or replaced character that
# is not a digit (bus members such as DQ1 / DQ2 or CA1 / CA10 are not reported).
proc ::netcheck::within1 {a b} {
    if {$a eq $b} { return 0 }
    set la [string length $a]; set lb [string length $b]
    if {abs($la - $lb) > 1} { return 0 }
    set i 0; set j 0; set diff 0; set chars ""
    while {$i < $la && $j < $lb} {
        set ca [string index $a $i]; set cb [string index $b $j]
        if {$ca eq $cb} { incr i; incr j; continue }
        if {[incr diff] > 1} { return 0 }
        if {$la > $lb} { append chars $ca; incr i } elseif {$lb > $la} { append chars $cb; incr j } else { append chars $ca$cb; incr i; incr j }
    }
    if {$i < $la} { append chars [string range $a $i end] }
    if {$j < $lb} { append chars [string range $b $j end] }
    incr diff [expr {($la - $i) + ($lb - $j)}]
    return [expr {$diff == 1 && ![regexp {^\d+$} $chars]}]
}

# ------------------------------------------------------------------ reading

# Reads the whole design into the arrays below (namespace variables):
#   pins(key)   list of {ref num name page}
#   sym(kind,key) list of pages   kind: off glob port alias
#   names(key)  the net's name, auto(key) 1 for auto-named nets
#   unconnected list of {ref num name page}
proc ::netcheck::read_design {{progress ""}} {
    variable pins; variable sym; variable names; variable auto
    variable unconnected; variable pageSch; variable design; variable pageList
    catch {unset pins}; catch {unset sym}; catch {unset names}; catch {unset auto}; catch {unset pageSch}
    array set pins {}; array set sym {}; array set names {}; array set auto {}; array set pageSch {}
    set unconnected {}
    set pageList {}
    if {[catch {set d [GetActivePMDesign]}] || $d eq "" || $d eq "NULL"} {
        error "請先開啟一個設計（No design is open）"
    }
    set st [DboState]
    set design [cstr $d GetName]
    # page count for the progress text
    set total 0
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} { incr total; set pg [$pit NextPage $st] }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}

    set n 0
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set schname [cstr $sch GetName]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set page [cstr $pg GetName]
            set pageSch($page) $schname
            lappend pageList $page
            incr n
            if {$progress ne ""} { catch {{*}$progress "讀取第 $n / $total 頁：$page"} }
            read_page $pg $page $st
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    return $n
}

proc ::netcheck::addnet {page name} {
    variable names; variable auto; variable pins
    set k [key $page $name]
    if {![info exists names($k)]} {
        set names($k) $name
        set auto($k) [is_auto $name]
        set pins($k) {}
    }
    return $k
}

proc ::netcheck::addsym {kind page name} {
    variable sym
    if {$name eq ""} return
    set k [addnet $page $name]
    if {![info exists sym($kind,$k)] || [lsearch -exact $sym($kind,$k) $page] < 0} { lappend sym($kind,$k) $page }
}

proc ::netcheck::read_page {pg page st} {
    variable pins; variable unconnected
    set it [$pg NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set ref [cstr $inst GetReference]
        set pit [$inst NewPinsIter $st]
        set pin [$pit NextPin $st]
        while {$pin != "NULL"} {
            set num [cstr $pin GetPinNumber]
            set pname [cstr $pin GetPinName]
            set net [netname $pin $st]
            if {$net ne ""} {
                set k [addnet $page $net]
                lappend pins($k) [list $ref $num $pname $page]
            } else {
                set nc 0
                catch {set nc [expr {[$pin GetIsNoConnect $st] ? 1 : 0}]}
                if {!$nc} { lappend unconnected [list $ref $num $pname $page] }
            }
            set pin [$pit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $pit}
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}

    catch {
        set it [$pg NewWiresIter $st]
        set w [$it NextWire $st]
        while {$w != "NULL"} {
            if {![catch {set ait [$w NewAliasesIter $st]}]} {
                set a [$ait NextAlias $st]
                while {$a != "NULL"} { addsym alias $page [cstr $a GetName]; set a [$ait NextAlias $st] }
                catch {delete_DboWireAliasesIter $ait}
            }
            set w [$it NextWire $st]
        }
        catch {delete_DboPageWiresIter $it}
    }
    catch {
        set it [$pg NewGlobalsIter $st]
        set o [$it NextGlobal $st]
        while {$o != "NULL"} { addsym glob $page [cstr $o GetName]; set o [$it NextGlobal $st] }
        catch {delete_DboPageGlobalsIter $it}
    }
    catch {
        set it [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]
        set o [$it NextOffPageConnector $st]
        while {$o != "NULL"} { addsym off $page [cstr $o GetName]; set o [$it NextOffPageConnector $st] }
        catch {delete_DboPageOffPageConnectorsIter $it}
    }
    catch {
        set it [$pg NewPortsIter $st]
        set o [$it NextPort $st]
        while {$o != "NULL"} { addsym port $page [cstr $o GetName]; set o [$it NextPort $st] }
        catch {delete_DboPagePortsIter $it}
    }
}

# every page a net appears on (pins and symbols)
proc ::netcheck::netpages {k} {
    variable pins; variable sym
    set out {}
    foreach p $pins($k) { lappend out [lindex $p 3] }
    foreach kind {off glob port alias} { if {[info exists sym($kind,$k)]} { set out [concat $out $sym($kind,$k)] } }
    return [lsort -unique -dictionary $out]
}

proc ::netcheck::symp {kind k} {
    variable sym
    if {[info exists sym($kind,$k)]} { return $sym($kind,$k) }
    return {}
}

# ------------------------------------------------------------------ checks

# Each finding: {category page text}
proc ::netcheck::run_checks {} {
    variable pins; variable names; variable auto; variable unconnected; variable on
    set out {}

    # names that carry an off-page connector
    set offkeys {}
    foreach k [array names names] { if {[llength [symp off $k]]} { lappend offkeys $k } }

    # off-page on one page only
    set single {}
    foreach k $offkeys {
        set op [symp off $k]
        if {[llength $op] == 1} {
            lappend single $k
            if {$on(offpage)} {
                set pg [lindex $op 0]
                set else {}
                foreach p [netpages $k] { if {$p ne $pg} { lappend else $p } }
                set t "$names($k)：只有這一頁有 off-page"
                if {[llength $else]} { append t "（網路也出現在 [join $else {, }]，但那裡沒有 off-page）" }
                lappend out [list offpage $pg $t]
            }
        }
    }

    # same name apart from case and "_"
    if {$on(similar)} {
        array set grp {}
        foreach k [array names names] {
            if {$auto($k)} continue
            lappend grp([string map {_ ""} [string tolower $names($k)]]) $k
        }
        foreach g [array names grp] {
            if {[llength $grp($g)] < 2} continue
            set parts {}
            set first ""
            foreach k [lsort -dictionary $grp($g)] {
                set pg [netpages $k]
                if {$first eq ""} { set first [lindex $pg 0] }
                lappend parts "$names($k)（[join [lrange $pg 0 3] {, }][expr {[llength $pg] > 4 ? " 等 [llength $pg] 頁" : ""}]）"
            }
            lappend out [list similar $first [join $parts "  vs  "]]
        }
    }

    # one-page off-page whose name is one character away from a connector on another page
    if {$on(typo)} {
        # compare only names of length L-1, L, L+1
        array set byLen {}
        foreach m $offkeys { lappend byLen([string length $names($m)]) $m }
        foreach k $single {
            set pg [lindex [symp off $k] 0]
            set near {}
            set L [string length $names($k)]
            set cand {}
            foreach l [list [expr {$L - 1}] $L [expr {$L + 1}]] { if {[info exists byLen($l)]} { set cand [concat $cand $byLen($l)] } }
            foreach m $cand {
                if {$m eq $k || [lsearch -exact [symp off $m] $pg] >= 0} continue
                if {[string equal -nocase $names($m) $names($k)]} continue
                if {[within1 $names($m) $names($k)]} { lappend near "$names($m)（[join [symp off $m] {, }]）" }
            }
            if {[llength $near]} { lappend out [list typo $pg "$names($k) 可能是 [join $near { 或 }] 打錯"] }
        }
    }

    # single-pin nets, dangling wires, names without pins
    foreach k [array names names] {
        set np [llength $pins($k)]
        set conn [expr {[llength [symp off $k]] + [llength [symp port $k]]}]
        if {$np == 0} {
            if {$on(empty) && !$auto($k)} {
                set what {}
                foreach {kind lab} {off off-page glob 電源符號 port port alias 網路名稱} { if {[llength [symp $kind $k]]} { lappend what $lab } }
                set pg [netpages $k]
                lappend out [list empty [lindex $pg 0] "$names($k)：沒有接到任何腳位（只有[join $what {、}]，在 [join $pg {, }]）"]
            }
        } elseif {$np == 1} {
            lassign [lindex $pins($k) 0] ref num pname page
            if {$auto($k)} {
                if {$on(dangling)} { lappend out [list dangling $page "[pintext $ref $num $pname] 的線沒有接到任何東西"] }
            } elseif {$on(single) && !$conn} {
                set t "$names($k)：只接 [pintext $ref $num $pname]"
                if {[llength [symp glob $k]]} { append t "（電源符號）" }
                lappend out [list single $page $t]
            }
        }
    }

    # unconnected pins, grouped by part
    if {$on(unconnected)} {
        array set byPart {}
        foreach q $unconnected {
            lassign $q ref num pname page
            lappend byPart($ref|$page) [string range [pintext $ref $num $pname] [string length $ref.] end]
        }
        foreach rp [lsort -dictionary [array names byPart]] {
            lassign [split $rp |] ref page
            set l $byPart($rp)
            set t "$ref：[llength $l] 個腳位未接 [join [lrange $l 0 29] { }]"
            if {[llength $l] > 30} { append t " …" }
            lappend out [list unconnected $page $t]
        }
    }

    # nets on several pages where some page has no off-page, power symbol or port
    if {$on(byname)} {
        foreach k [array names names] {
            if {$auto($k)} continue
            set pg [netpages $k]
            if {[llength $pg] < 2} continue
            set bare {}
            foreach p $pg {
                if {[lsearch -exact [symp off $k] $p] < 0 && [lsearch -exact [symp glob $k] $p] < 0 && [lsearch -exact [symp port $k] $p] < 0} { lappend bare $p }
            }
            if {[llength $bare]} { lappend out [list byname [lindex $bare 0] "$names($k)：在 [join $bare {, }] 沒有 off-page／電源符號／port，只靠名稱相連"] }
        }
    }

    # in page order, then text
    variable pageList
    array set pos {}
    set i 0
    foreach p $pageList { set pos($p) [incr i] }
    set keyed {}
    foreach f $out {
        set p [lindex $f 1]
        lappend keyed [list [expr {[info exists pos($p)] ? $pos($p) : 99999}] $f]
    }
    set out {}
    foreach x [lsort -integer -index 0 [lsort -dictionary -index {1 2} $keyed]] { lappend out [lindex $x 1] }
    return $out
}

# ------------------------------------------------------------------ export

proc ::netcheck::export_csv {path findings} {
    variable labels
    set f [open $path w]
    fconfigure $f -encoding utf-8 -translation crlf
    puts -nonewline $f "﻿"
    puts $f "類別,頁面,說明"
    foreach x $findings {
        lassign $x cat page text
        set row {}
        foreach c [list $labels($cat) $page $text] { lappend row "\"[string map {\" \"\"} $c]\"" }
        puts $f [join $row ,]
    }
    close $f
}

# ------------------------------------------------------------------ dialog

proc ::netcheck::show {args} {
    if {[catch {package require Tk 8.6} e]} { log "Tk is not available: $e"; return }
    update
    catch {wm withdraw .}
    set w .netcheck
    if {[winfo exists $w]} { front; return }
    toplevel $w
    wm title $w "網路檢查 Net Check $::netcheck::version"
    catch {wm attributes $w -toolwindow 1}
    set f [ttk::frame $w.f -padding 10]
    pack $f -fill both -expand 1

    ttk::label $f.design -text "按「開始檢查」讀取目前開啟的設計（只讀，不會修改設計）" -font {TkDefaultFont 10 bold}
    grid $f.design -row 0 -column 0 -columnspan 2 -sticky w -pady {0 6}

    set c [ttk::labelframe $f.checks -text "檢查項目" -padding 6]
    set i 0
    foreach k $::netcheck::order {
        ttk::checkbutton $c.$k -text $::netcheck::labels($k) -variable ::netcheck::on($k)
        grid $c.$k -row [expr {$i / 4}] -column [expr {$i % 4}] -sticky w -padx {0 14}
        incr i
    }
    grid $c -row 1 -column 0 -columnspan 2 -sticky ew

    ttk::frame $f.btn
    ttk::button $f.btn.run -text "開始檢查" -command ::netcheck::run
    ttk::button $f.btn.csv -text "匯出 CSV" -command ::netcheck::export -state disabled
    ttk::button $f.btn.close -text "關閉" -command [list destroy $w]
    ttk::label $f.btn.status -text ""
    pack $f.btn.run $f.btn.csv -side left -padx {0 6}
    pack $f.btn.status -side left -padx 8
    pack $f.btn.close -side right
    grid $f.btn -row 2 -column 0 -columnspan 2 -sticky ew -pady 8

    ttk::treeview $f.tree -columns {page text} -show {tree headings} -selectmode browse
    $f.tree heading #0 -text "類別"
    $f.tree heading page -text "頁面"
    $f.tree heading text -text "說明"
    $f.tree column #0 -width 210 -stretch 0
    $f.tree column page -width 190 -stretch 0
    $f.tree column text -width 760
    ttk::scrollbar $f.sb -command [list $f.tree yview]
    $f.tree configure -yscrollcommand [list $f.sb set]
    grid $f.tree -row 3 -column 0 -sticky nsew
    grid $f.sb -row 3 -column 1 -sticky ns
    ttk::label $f.hint -text "雙擊一行可跳到該頁。" -foreground "#555"
    grid $f.hint -row 4 -column 0 -columnspan 2 -sticky w -pady {4 0}
    grid columnconfigure $f 0 -weight 1
    grid rowconfigure $f 3 -weight 1
    bind $f.tree <Double-1> ::netcheck::jump
    update idletasks
    wm minsize $w 760 420
    wm geometry $w 1180x640
    front
}

# Tk windows open behind Capture's main window: bring it forward once
proc ::netcheck::front {} {
    set w .netcheck
    catch {wm deiconify $w; raise $w; wm attributes $w -topmost 1; focus -force $w}
    after 300 [list catch [list wm attributes $w -topmost 0]]
}

proc ::netcheck::status {msg} {
    if {[winfo exists .netcheck.f.btn.status]} { .netcheck.f.btn.status configure -text $msg; update }
}

proc ::netcheck::run {} {
    variable findings; variable labels; variable order; variable design
    set f .netcheck.f
    set t $f.tree
    $t delete [$t children {}]
    $f.btn.run configure -state disabled
    $f.btn.csv configure -state disabled
    . configure -cursor watch
    set err [catch {
        set t0 [clock milliseconds]
        set n [read_design ::netcheck::status]
        status "檢查中…"
        set findings [run_checks]
        set sec [format %.1f [expr {([clock milliseconds] - $t0) / 1000.0}]]
    } msg]
    . configure -cursor ""
    $f.btn.run configure -state normal
    if {$err} {
        status ""
        tk_messageBox -parent .netcheck -icon error -title "網路檢查" -message "沒有完成：$msg"
        log "failed: $msg"
        return
    }
    array set cnt {}
    foreach k $order { set cnt($k) 0 }
    foreach x $findings { incr cnt([lindex $x 0]) }
    foreach k $order {
        if {!$::netcheck::on($k)} continue
        $t insert {} end -id $k -text "$labels($k)（$cnt($k)）" -open [expr {$cnt($k) > 0 && $cnt($k) <= 200}]
    }
    set i 0
    foreach x $findings {
        lassign $x cat page text
        $t insert $cat end -id r[incr i] -text "" -values [list $page $text]
    }
    $f.design configure -text "設計：[file tail $design]　共 $n 頁　發現 [llength $findings] 項（$sec 秒）"
    $f.btn.csv configure -state [expr {[llength $findings] ? "normal" : "disabled"}]
    status ""
    log "[file tail $design]: [llength $findings] findings"
}

proc ::netcheck::jump {} {
    variable pageSch
    set t .netcheck.f.tree
    set id [$t focus]
    if {$id eq "" || [$t parent $id] eq ""} return
    set page [lindex [$t item $id -values] 0]
    if {![info exists pageSch($page)]} return
    if {[catch {OPage $pageSch($page) $page} e]} {
        tk_messageBox -parent .netcheck -icon warning -title "網路檢查" -message "無法開啟 $page：$e"
    }
}

proc ::netcheck::export {} {
    variable findings; variable design
    set dir [file dirname $design]
    set name "[file rootname [file tail $design]]_netcheck_[clock format [clock seconds] -format %Y%m%d_%H%M%S].csv"
    set path [tk_getSaveFile -parent .netcheck -title "匯出 CSV" -initialdir $dir -initialfile $name \
        -defaultextension .csv -filetypes {{CSV {.csv}}}]
    if {$path eq ""} return
    if {[catch {export_csv $path $findings} e]} {
        tk_messageBox -parent .netcheck -icon error -title "匯出 CSV" -message "無法寫入 $path：$e"
        return
    }
    status "已匯出 [file nativename $path]"
}

# ------------------------------------------------------------------ menu

proc ::netcheck::true {args} { return true }
proc ::netcheck::enabled {args} {
    if {[catch {GetActivePMDesign} d] || $d eq "" || $d eq "NULL"} { return false }
    return true
}

proc ::netcheck::install_menu {} {
    catch {UnregisterAction "NetCheckAction"}
    catch {UnregisterAction "NetCheckUpdate"}
    RegisterAction "NetCheckAction" "::netcheck::true" "" "::netcheck::show" ""
    RegisterAction "NetCheckUpdate" "::netcheck::true" "" "::netcheck::enabled" ""
    catch {
        InsertXMLMenu [list [list "Tools" "NetCheckMenu"] "" "" [list "action" "Net C&heck..." "0" "NetCheckAction" "NetCheckUpdate" "" "" "" "Check nets and off-page connectors"] ""]
    }
}

# loaded by the Claude engine (captools.tcl): no menus
if {![info exists ::capturemate_nomenu]} { ::netcheck::install_menu }
