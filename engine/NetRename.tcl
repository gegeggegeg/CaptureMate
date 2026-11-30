# NetRename.tcl -- OrCAD Capture 22.1 batch net rename
#
# Renames nets by rules across the whole design. Every object that names a
# net is renamed together: net aliases (net names on wires), power/ground
# symbols, off-page connectors and ports. The page nets are then renamed to
# the name Capture computes from those symbols, and every pin is checked.
#
#   Rules, one per line:   OLD => NEW
#   Match modes:  whole name | replace text inside names | regular expression
#
# Safety: preview first; a new name that already belongs to another net on
# the same page is refused (it would short the two nets); a new name used on
# other pages is flagged (the nets will be joined); bus names are skipped.
# The DSN is copied before the change and nothing is saved.
#
# Started from Tools > Net Rename... or the Command Window: ::netrename::show
# Loaded by capAutoLoad/zzNetRenameInit.tcl (source -encoding utf-8).

namespace eval ::netrename {
    variable version 1.0
    variable mode exact
    variable nocase 0
    variable backup 1
    variable plan {}
    variable rulesText ""
    variable lastReport {}
    variable busy 0
}

# ------------------------------------------------------------------ helpers

proc ::netrename::cstr {obj method args} {
    set c [DboTclHelper_sMakeCString]
    $obj $method {*}$args $c
    return [DboTclHelper_sGetConstCharPtr $c]
}

proc ::netrename::netname {obj st} {
    if {[catch {set n [$obj GetNet $st]}] || $n == "NULL"} { return "" }
    return [cstr $n GetNetName]
}

proc ::netrename::log {msg} {
    catch {DboState_WriteToSessionLog [DboTclHelper_sMakeCString "NetRename: $msg"]}
}

proc ::netrename::design {} {
    if {[catch {set d [GetActivePMDesign]}] || $d eq "" || $d eq "NULL"} {
        error "請先開啟一個設計（No design is open）"
    }
    return $d
}

array set ::netrename::kindLabel {alias 網路名稱 global 電源符號 offpage off-page port port}

# ------------------------------------------------------------------ rules

# Returns a list of {old new}; errors on a malformed line.
proc ::netrename::parse_rules {text} {
    set rules {}
    set n 0
    foreach line [split $text \n] {
        incr n
        set l [string trim $line]
        if {$l eq "" || [string index $l 0] eq "#"} continue
        if {[regexp {^(.*?)\s*(?:=>|\t)\s*(.*)$} $l -> old new]} {
            set old [string trim $old]; set new [string trim $new]
        } else {
            error "第 $n 行格式不對：「$l」（應為 舊名稱 => 新名稱）"
        }
        if {$old eq ""} { error "第 $n 行沒有舊名稱" }
        lappend rules [list $old $new]
    }
    if {![llength $rules]} { error "請輸入至少一條規則（舊名稱 => 新名稱）" }
    return $rules
}

# New name for one name ("" = unchanged).
proc ::netrename::map_name {name rules mode nocase} {
    switch $mode {
        exact {
            foreach r $rules {
                lassign $r old new
                if {$nocase ? [string equal -nocase $name $old] : $name eq $old} { return $new }
            }
            return ""
        }
        text {
            set out $name
            foreach r $rules {
                lassign $r old new
                if {$nocase} {
                    # case-insensitive literal replace
                    set re "(?i)[regsub -all {[][\\^$.|?*+(){}]} $old {\\&}]"
                    set out [regsub -all -- $re $out [string map {\\ \\\\ & \\&} $new]]
                } else {
                    set out [string map [list $old $new] $out]
                }
            }
            return [expr {$out eq $name ? "" : $out}]
        }
        regex {
            set out $name
            foreach r $rules {
                lassign $r old new
                set re [expr {$nocase ? "(?i)$old" : $old}]
                if {[catch {set out [regsub -all -- $re $out $new]} e]} { error "正規表示式「$old」有誤：$e" }
            }
            return [expr {$out eq $name ? "" : $out}]
        }
    }
}

# ------------------------------------------------------------------ reading

# Every object that names a net, and the net names found on each page.
#   objs: list of {kind page obj name}
#   pageNets(page): net names on the page (pins and symbols)
#   pageObj(page): the DboPage, pageSch(page): schematic name
proc ::netrename::scan_design {} {
    variable objs; variable pageNets; variable pageObj; variable pageSch; variable designPath; variable pageList
    catch {unset pageNets}; catch {unset pageObj}; catch {unset pageSch}
    array set pageNets {}; array set pageObj {}; array set pageSch {}
    set objs {}; set pageList {}
    set d [design]
    set designPath [cstr $d GetName]
    set st [DboState]
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set schname [cstr $sch GetName]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set page [cstr $pg GetName]
            set pageObj($page) $pg; set pageSch($page) $schname
            lappend pageList $page
            set names [dict create]
            # pins
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            while {$inst != "NULL"} {
                set qit [$inst NewPinsIter $st]
                set pin [$qit NextPin $st]
                while {$pin != "NULL"} {
                    set n [netname $pin $st]
                    if {$n ne ""} { dict set names $n 1 }
                    set pin [$qit NextPin $st]
                }
                catch {delete_DboPartInstPinsIter $qit}
                set inst [$it NextPartInst $st]
            }
            catch {delete_DboPagePartInstsIter $it}
            # aliases on wires
            catch {
                set it [$pg NewWiresIter $st]
                set w [$it NextWire $st]
                while {$w != "NULL"} {
                    if {![catch {set ait [$w NewAliasesIter $st]}]} {
                        set a [$ait NextAlias $st]
                        while {$a != "NULL"} {
                            set nm [cstr $a GetName]
                            lappend objs [list alias $page $a $nm]
                            dict set names $nm 1
                            set a [$ait NextAlias $st]
                        }
                        catch {delete_DboWireAliasesIter $ait}
                    }
                    set w [$it NextWire $st]
                }
                catch {delete_DboPageWiresIter $it}
            }
            foreach {kind iter next del} {
                global  NewGlobalsIter NextGlobal delete_DboPageGlobalsIter
                offpage NewOffPageConnectorsIter NextOffPageConnector delete_DboPageOffPageConnectorsIter
                port    NewPortsIter NextPort delete_DboPagePortsIter
            } {
                catch {
                    if {$kind eq "offpage"} { set it [$pg $iter $st $::IterDefs_ALL] } else { set it [$pg $iter $st] }
                    set o [$it $next $st]
                    while {$o != "NULL"} {
                        set nm [cstr $o GetName]
                        lappend objs [list $kind $page $o $nm]
                        dict set names $nm 1
                        set o [$it $next $st]
                    }
                    catch {$del $it}
                }
            }
            set pageNets($page) [dict keys $names]
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
}

# ------------------------------------------------------------------ plan

# Returns dict: changes {kind page old new}..., nets {page old new}...,
#   errors {...}, warnings {...}, skipped {...}, renames (old -> new)
proc ::netrename::make_plan {rules mode nocase} {
    variable objs; variable pageNets
    scan_design
    set changes {}; set errors {}; set warnings {}; set skipped {}
    set renames [dict create]
    foreach o $objs {
        lassign $o kind page obj name
        set new [map_name $name $rules $mode $nocase]
        if {$new eq "" || $new eq $name} continue
        if {[string first "\[" $name] >= 0 || [string first "\[" $new] >= 0} {
            lappend skipped "$page：$name（匯流排名稱不處理）"
            continue
        }
        lappend changes [list $kind $page $name $new]
        dict set renames $name $new
    }
    # nets to rename on each page
    set nets [dict create]
    foreach c $changes {
        lassign $c kind page old new
        dict set nets "$page\x01$old" $new
    }
    # all names after the change, for merge checks
    set renamedAway [dict keys $renames]
    set allAfter [dict create]
    foreach page [array names pageNets] {
        foreach n $pageNets($page) {
            if {[dict exists $renames $n]} { dict set allAfter [dict get $renames $n] 1 } else { dict set allAfter $n 1 }
        }
    }
    # checks per new name
    set newFrom [dict create]
    dict for {old new} $renames { dict lappend newFrom $new $old }
    dict for {new olds} $newFrom {
        if {[regexp {\s} $new]} { lappend errors "新名稱「$new」含有空白" }
        if {[string length $new] > 31} { lappend warnings "新名稱「$new」超過 31 個字元，部分 netlist 格式可能不接受" }
        if {[llength [lsort -unique $olds]] > 1} {
            lappend warnings "[join [lsort -unique $olds] {、}] 都會改成「$new」，這些網路會被連在一起"
        }
    }
    # same page: the new name already belongs to a net that is not renamed
    dict for {key new} $nets {
        lassign [split $key \x01] page old
        foreach n $pageNets($page) {
            if {$n eq $new && ![dict exists $renames $n]} {
                lappend errors "$page：已經有網路「$new」，把「$old」改成同名會讓兩條網路短路"
            }
        }
    }
    # other pages: the new name exists elsewhere and is not renamed
    set existing [dict create]
    foreach page [array names pageNets] {
        foreach n $pageNets($page) { if {![dict exists $renames $n]} { dict lappend existing $n $page } }
    }
    dict for {new olds} $newFrom {
        if {[dict exists $existing $new]} {
            set pgs [lsort -unique [dict get $existing $new]]
            lappend warnings "「$new」已經存在於 [join [lrange $pgs 0 4] {, }][expr {[llength $pgs] > 5 ? " 等 [llength $pgs] 頁" : ""}]，改名後「[join [lsort -unique $olds] {、}]」會跟它相連"
        }
    }
    set netList {}
    dict for {key new} $nets { lassign [split $key \x01] page old; lappend netList [list $page $old $new] }
    return [dict create changes $changes nets $netList errors [lsort -unique $errors] warnings [lsort -unique $warnings] skipped $skipped renames $renames]
}

# ------------------------------------------------------------------ apply

proc ::netrename::backup_dsn {path} {
    if {![file exists $path]} { error "找不到設計檔 $path，無法備份" }
    set copy "[file rootname $path]_before_rename_[clock format [clock seconds] -format %Y%m%d_%H%M%S][file extension $path]"
    file copy -force $path $copy
    return $copy
}

proc ::netrename::is_modified {} {
    set m 0
    catch {set m [[design] IsModified]}
    return [expr {$m ? 1 : 0}]
}


# Distinct nets of a page, found through pins and wires.
proc ::netrename::page_nets {pg st} {
    set nets [dict create]
    set it [$pg NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set qit [$inst NewPinsIter $st]
        set pin [$qit NextPin $st]
        while {$pin != "NULL"} {
            if {![catch {set n [$pin GetNet $st]}] && $n != "NULL"} { dict set nets $n 1 }
            set pin [$qit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $qit}
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    catch {
        set it [$pg NewWiresIter $st]
        set w [$it NextWire $st]
        while {$w != "NULL"} {
            if {![catch {set n [$w GetNet $st]}] && $n != "NULL"} { dict set nets $n 1 }
            set w [$it NextWire $st]
        }
        catch {delete_DboPageWiresIter $it}
    }
    return [dict keys $nets]
}

proc ::netrename::page_net_names {pg st} {
    set out {}
    foreach n [page_nets $pg $st] { lappend out [cstr $n GetNetName] }
    return [lsort -unique $out]
}

# Gives every net of the page the name Capture computes from its symbols.
# Returns {nets-renamed list-of-"old->new"}.
proc ::netrename::recompute_page {pg st} {
    set cnt 0; set changed {}
    foreach n [page_nets $pg $st] {
        set cur [cstr $n GetNetName]
        set c [DboTclHelper_sMakeCString]
        if {[catch {$n ComputeNetName $c}]} continue
        set comp [DboTclHelper_sGetConstCharPtr $c]
        if {$comp eq "" || $comp eq $cur} continue
        if {![catch {$n SetName [DboTclHelper_sMakeCString $comp]}]} {
            catch {$n MarkModified}
            incr cnt
            lappend changed "$cur->$comp"
        }
    }
    return [list $cnt $changed]
}

# Applies the plan made from the same rules. Returns a result dict.
proc ::netrename::apply_plan {rules mode nocase dobackup} {
    variable objs; variable pageObj; variable designPath
    set p [make_plan $rules $mode $nocase]
    if {[llength [dict get $p errors]]} { error "預覽有錯誤，沒有執行：[lindex [dict get $p errors] 0]" }
    if {![llength [dict get $p changes]]} { error "沒有符合規則的名稱" }
    set bk ""
    if {$dobackup} { set bk [backup_dsn $designPath] }
    set st [DboState]
    set renames [dict get $p renames]
    # 1. symbols and aliases
    set done 0; set failed {}
    set touched [dict create]
    foreach o $objs {
        lassign $o kind page obj name
        if {![dict exists $renames $name]} continue
        if {[string first "\[" $name] >= 0} continue
        set new [dict get $renames $name]
        if {[catch {$obj SetName [DboTclHelper_sMakeCString $new]} e] || [cstr $obj GetName] ne $new} {
            lappend failed "$page：$::netrename::kindLabel($kind) $name 無法改名 $e"
            continue
        }
        catch {$obj MarkModified}
        dict set touched $page 1
        incr done
    }
    # 2. every net on a changed page takes the name Capture computes from its
    #    symbols (looking a net up by name is unreliable once it was renamed)
    set netDone 0; set netNotes {}
    set planned [dict create]
    foreach n [dict get $p nets] { lassign $n page old new; dict set planned "$page|$old->$new" 1 }
    dict for {page x} $touched {
        lassign [recompute_page $pageObj($page) $st] cnt changed
        incr netDone $cnt
        foreach ch $changed {
            if {![dict exists $planned "$page|$ch"]} {
                lappend netNotes "$page：網路 $ch 也依符號重新命名（改名前它的名稱就與符號不一致）"
            }
        }
    }
    dict for {page x} $touched { catch {$pageObj($page) MarkModified} }
    catch {DboSession_MarkAllLibForSave $::DboSession_s_pDboSession [design]}
    catch {UpdateActiveSchematicFrame}
    # 3. check: no pin or symbol still carries a renamed name
    scan_design
    variable pageNets
    set left {}
    dict for {old new} $renames {
        foreach page [array names pageNets] {
            if {[lsearch -exact $pageNets($page) $old] >= 0} { lappend left "$page：仍有「$old」" }
        }
    }
    set report {}
    foreach c [dict get $p changes] {
        lassign $c kind page old new
        lappend report [list $page $::netrename::kindLabel($kind) $old $new]
    }
    log "renamed $done objects, $netDone page nets"
    return [dict create plan $p done $done netDone $netDone failed $failed notes $netNotes left [lsort -unique $left] backup $bk report $report]
}

# ------------------------------------------------------------------ dialog

proc ::netrename::show {args} {
    if {[catch {package require Tk 8.6} e]} { log "Tk is not available: $e"; return }
    update
    catch {wm withdraw .}
    set w .netrename
    if {[winfo exists $w]} { front; return }
    toplevel $w
    wm title $w "批次改網路名稱 Net Rename $::netrename::version"
    catch {wm attributes $w -toolwindow 1}
    set f [ttk::frame $w.f -padding 10]
    pack $f -fill both -expand 1

    ttk::label $f.design -text "" -font {TkDefaultFont 10 bold}
    grid $f.design -row 0 -column 0 -columnspan 2 -sticky w -pady {0 6}

    ttk::label $f.l1 -text "規則（一行一條：舊名稱 => 新名稱；# 開頭為註解）"
    grid $f.l1 -row 1 -column 0 -columnspan 2 -sticky w
    text $f.rules -height 6 -width 60 -wrap none -font {TkFixedFont 10} -undo 1
    $f.rules insert end "# 例：\n# VCC3V3_SB => +V3.3_SB\n"
    grid $f.rules -row 2 -column 0 -columnspan 2 -sticky ew -pady {2 6}

    ttk::frame $f.opt
    ttk::label $f.opt.l -text "比對方式："
    ttk::radiobutton $f.opt.r1 -text "完整名稱" -value exact -variable ::netrename::mode
    ttk::radiobutton $f.opt.r2 -text "名稱中的文字取代" -value text -variable ::netrename::mode
    ttk::radiobutton $f.opt.r3 -text "正規表示式" -value regex -variable ::netrename::mode
    ttk::checkbutton $f.opt.nc -text "不分大小寫" -variable ::netrename::nocase
    pack $f.opt.l $f.opt.r1 $f.opt.r2 $f.opt.r3 $f.opt.nc -side left -padx {0 10}
    grid $f.opt -row 3 -column 0 -columnspan 2 -sticky w

    ttk::checkbutton $f.bk -text "執行前備份設計檔（複製到同一資料夾，檔名加 _before_rename_日期時間）" -variable ::netrename::backup
    grid $f.bk -row 4 -column 0 -columnspan 2 -sticky w -pady {4 0}

    ttk::frame $f.btn
    ttk::button $f.btn.prev -text "預覽" -command ::netrename::preview
    ttk::button $f.btn.run -text "執行改名" -command ::netrename::run -state disabled
    ttk::button $f.btn.csv -text "匯出清單 CSV" -command ::netrename::export -state disabled
    ttk::button $f.btn.close -text "關閉" -command [list destroy $w]
    pack $f.btn.prev $f.btn.run $f.btn.csv -side left -padx {0 6}
    pack $f.btn.close -side right
    grid $f.btn -row 5 -column 0 -columnspan 2 -sticky ew -pady 8

    ttk::label $f.sum -text "" -justify left -wraplength 1000
    grid $f.sum -row 6 -column 0 -columnspan 2 -sticky w

    ttk::treeview $f.tree -columns {page kind new} -show {tree headings} -selectmode browse
    $f.tree heading #0 -text "舊名稱／訊息"
    $f.tree heading page -text "頁面"
    $f.tree heading kind -text "類型"
    $f.tree heading new -text "新名稱"
    $f.tree column #0 -width 330
    $f.tree column page -width 260 -stretch 0
    $f.tree column kind -width 90 -stretch 0
    $f.tree column new -width 300
    $f.tree tag configure err -foreground "#b00"
    $f.tree tag configure warn -foreground "#a60"
    ttk::scrollbar $f.sb -command [list $f.tree yview]
    $f.tree configure -yscrollcommand [list $f.sb set]
    grid $f.tree -row 7 -column 0 -sticky nsew -pady {4 0}
    grid $f.sb -row 7 -column 1 -sticky ns -pady {4 0}
    ttk::label $f.hint -text "雙擊一行可跳到該頁。改名後不會自動存檔：確認無誤再存檔；要復原就關閉設計選「不存檔」。" -foreground "#555"
    grid $f.hint -row 8 -column 0 -columnspan 2 -sticky w -pady {4 0}
    grid columnconfigure $f 0 -weight 1
    grid rowconfigure $f 7 -weight 1
    bind $f.tree <Double-1> ::netrename::jump
    bind $f.rules <<Modified>> {::netrename::dirty}
    trace add variable ::netrename::mode write ::netrename::dirty
    trace add variable ::netrename::nocase write ::netrename::dirty

    if {![catch {design} d]} { $f.design configure -text "設計：[file tail [cstr $d GetName]]" }
    update idletasks
    wm minsize $w 760 520
    wm geometry $w 1100x700
    front
}

proc ::netrename::front {} {
    set w .netrename
    catch {wm deiconify $w; raise $w; wm attributes $w -topmost 1; focus -force $w}
    after 300 [list catch [list wm attributes $w -topmost 0]]
}

# rules or options changed after a preview: preview again before running
proc ::netrename::dirty {args} {
    set f .netrename.f
    if {![winfo exists $f] || $::netrename::busy} return
    catch {$f.rules edit modified 0}
    $f.btn.run configure -state disabled
}

proc ::netrename::rules {} {
    return [parse_rules [.netrename.f.rules get 1.0 end]]
}

proc ::netrename::fill {p {done ""}} {
    variable kindLabel
    set f .netrename.f
    set t $f.tree
    $t delete [$t children {}]
    set i 0
    foreach e [dict get $p errors] { $t insert {} end -id m[incr i] -text "錯誤：$e" -tags err }
    foreach e [dict get $p warnings] { $t insert {} end -id m[incr i] -text "注意：$e" -tags warn }
    foreach e [dict get $p skipped] { $t insert {} end -id m[incr i] -text "略過：$e" -tags warn }
    # group by old name
    set groups [dict create]
    foreach c [dict get $p changes] { dict lappend groups [lindex $c 2] $c }
    foreach old [lsort -dictionary [dict keys $groups]] {
        set list [dict get $groups $old]
        set new [lindex $list 0 3]
        set cnt [dict create]
        set pages [dict create]
        foreach c $list { dict incr cnt [lindex $c 0]; dict set pages [lindex $c 1] 1 }
        set parts {}
        foreach k {global offpage alias port} { if {[dict exists $cnt $k]} { lappend parts "$kindLabel($k) [dict get $cnt $k]" } }
        set gid g[incr i]
        $t insert {} end -id $gid -text $old -values [list "[dict size $pages] 頁" [join $parts "、"] $new] -open 0
        foreach c [lsort -dictionary -index 1 $list] {
            lassign $c kind page o n
            $t insert $gid end -id r[incr i] -text "" -values [list $page $kindLabel($kind) $n]
        }
    }
}

proc ::netrename::preview {} {
    variable plan; variable mode; variable nocase
    set f .netrename.f
    $f.btn.run configure -state disabled
    set ::netrename::busy 1
    catch {$f.rules edit modified 0}
    update
    set ::netrename::busy 0
    if {[catch {
        set r [rules]
        set plan [make_plan $r $mode $nocase]
    } e]} {
        $f.sum configure -text "沒有完成：$e" -foreground "#b00"
        return
    }
    fill $plan
    variable designPath
    $f.design configure -text "設計：[file tail $designPath]"
    set nobj [llength [dict get $plan changes]]
    set nnames [dict size [dict get $plan renames]]
    set nerr [llength [dict get $plan errors]]
    set nwarn [llength [dict get $plan warnings]]
    if {!$nobj} {
        $f.sum configure -text "沒有符合規則的名稱。" -foreground "#a60"
    } elseif {$nerr} {
        $f.sum configure -text "預覽：$nnames 個名稱、$nobj 個物件。有 $nerr 個錯誤，請先修改規則。" -foreground "#b00"
    } else {
        $f.sum configure -text "預覽：$nnames 個名稱、$nobj 個物件會改名[expr {$nwarn ? "，$nwarn 個注意事項（請先看過）" : ""}]。確認後按「執行改名」。" -foreground [expr {$nwarn ? "#a60" : "#1f5fae"}]
        $f.btn.run configure -state normal
    }
}

proc ::netrename::run {} {
    variable plan; variable mode; variable nocase; variable backup; variable lastReport
    set f .netrename.f
    set nobj [llength [dict get $plan changes]]
    set nnames [dict size [dict get $plan renames]]
    set warn [dict get $plan warnings]
    set msg "要把 $nnames 個名稱（$nobj 個物件）改名嗎？"
    if {[llength $warn]} { append msg "\n\n注意：\n[join [lrange $warn 0 5] \n]" }
    append msg "\n\n改名後不會自動存檔；要復原就關閉設計選「不存檔」，或使用備份檔。"
    if {[tk_messageBox -parent .netrename -icon warning -type yesno -default no -title "確認改名" -message $msg] ne "yes"} return
    if {$backup && [is_modified]} {
        if {[tk_messageBox -parent .netrename -icon question -type yesno -default yes -title "尚未存檔" \
            -message "設計有尚未存檔的修改。\n備份檔是「上次存檔」的版本，不含這些修改。\n\n仍要繼續嗎？"] ne "yes"} return
    }
    . configure -cursor watch; update
    set err [catch {set res [apply_plan [rules] $mode $nocase $backup]} e]
    . configure -cursor ""
    $f.btn.run configure -state disabled
    if {$err} {
        $f.sum configure -text "沒有完成：$e" -foreground "#b00"
        log "failed: $e"
        return
    }
    set lastReport [dict get $res report]
    fill [dict get $res plan]
    set t $f.tree
    set i 1000000
    foreach x [dict get $res failed] { $t insert {} 0 -id x[incr i] -text "失敗：$x" -tags err }
    foreach x [dict get $res left] { $t insert {} 0 -id x[incr i] -text "核對：$x" -tags err }
    foreach x [dict get $res notes] { $t insert {} 0 -id x[incr i] -text "注意：$x" -tags warn }
    set s "已改名：$nnames 個名稱、[dict get $res done] 個物件，並更新 [dict get $res netDone] 條頁面網路。"
    if {![llength [dict get $res left]] && ![llength [dict get $res failed]]} {
        append s "\n核對：所有腳位與符號都已沒有舊名稱。"
    } else {
        append s "\n核對：有 [expr {[llength [dict get $res left]] + [llength [dict get $res failed]]}] 處沒有改到，請看清單最上方。"
    }
    if {[dict get $res backup] ne ""} { append s "\n備份（上次存檔的版本）：[file nativename [dict get $res backup]]" }
    append s "\n尚未存檔：確認無誤再存檔；要復原就關閉設計並選「不存檔」。"
    $f.sum configure -text $s -foreground [expr {[llength [dict get $res left]] || [llength [dict get $res failed]] ? "#b00" : "#1f5fae"}]
    $f.btn.csv configure -state normal
}

proc ::netrename::jump {} {
    variable pageSch
    set t .netrename.f.tree
    set id [$t focus]
    if {$id eq "" || [$t parent $id] eq ""} return
    set page [lindex [$t item $id -values] 0]
    if {![info exists pageSch($page)]} return
    catch {OPage $pageSch($page) $page}
}

proc ::netrename::export {} {
    variable lastReport; variable designPath
    set name "[file rootname [file tail $designPath]]_rename_[clock format [clock seconds] -format %Y%m%d_%H%M%S].csv"
    set path [tk_getSaveFile -parent .netrename -title "匯出清單" -initialdir [file dirname $designPath] -initialfile $name \
        -defaultextension .csv -filetypes {{CSV {.csv}}}]
    if {$path eq ""} return
    if {[catch {
        set fh [open $path w]
        fconfigure $fh -encoding utf-8 -translation crlf
        puts -nonewline $fh "﻿"
        puts $fh "頁面,類型,舊名稱,新名稱"
        foreach r $lastReport {
            set row {}
            foreach c $r { lappend row "\"[string map {\" \"\"} $c]\"" }
            puts $fh [join $row ,]
        }
        close $fh
    } e]} {
        tk_messageBox -parent .netrename -icon error -title "匯出清單" -message "無法寫入 $path：$e"
        return
    }
    .netrename.f.sum configure -text "[.netrename.f.sum cget -text]\n已匯出 [file nativename $path]"
}

# ------------------------------------------------------------------ menu

proc ::netrename::true {args} { return true }
proc ::netrename::enabled {args} {
    if {[catch {GetActivePMDesign} d] || $d eq "" || $d eq "NULL"} { return false }
    return true
}

proc ::netrename::install_menu {} {
    catch {UnregisterAction "NetRenameAction"}
    catch {UnregisterAction "NetRenameUpdate"}
    RegisterAction "NetRenameAction" "::netrename::true" "" "::netrename::show" ""
    RegisterAction "NetRenameUpdate" "::netrename::true" "" "::netrename::enabled" ""
    catch {
        InsertXMLMenu [list [list "Tools" "NetRenameMenu"] "" "" [list "action" "Net &Rename..." "0" "NetRenameAction" "NetRenameUpdate" "" "" "" "Rename nets by rules"] ""]
    }
}

# loaded by the Claude engine (captools.tcl): no menus
if {![info exists ::capturemate_nomenu]} { ::netrename::install_menu }
