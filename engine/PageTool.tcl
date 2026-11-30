# PageTool.tcl -- OrCAD Capture 22.1 page numbering tool
#
# Insert a page at a page number, delete a page, renumber all pages, or check
# the numbering. Every change keeps four things in step on every page:
#   * the number prefix of the page name   (067_M.2_E-KEY... -> 068_M.2_E-KEY...)
#   * the title block's Page Number
#   * the title block's Page Count
#   * the intersheet references (IREF) of off-page connectors and ports
#
# Started from Tools > Page Numbering..., the toolbar button, or the Command
# Window:  ::pagetool::show
# Loaded by capAutoLoad/zzPageToolInit.tcl (source -encoding utf-8).
# Nothing is saved: close the design without saving to undo, or use the
# backup copy of the DSN made before each change.

namespace eval ::pagetool {
    variable version 1.0
    variable home [file dirname [file normalize [info script]]]
    variable maxname 31
    # dialog state
    variable action insert
    variable insNumber 1
    variable insName ""
    variable delChoice ""
    variable delOk 0
    variable backup 1
    variable pages {}
}

# ------------------------------------------------------------------ helpers

proc ::pagetool::cstr {obj method args} {
    set c [DboTclHelper_sMakeCString]
    $obj $method {*}$args $c
    return [DboTclHelper_sGetConstCharPtr $c]
}

proc ::pagetool::prop {obj name} {
    set c [DboTclHelper_sMakeCString $name]
    set v [DboTclHelper_sMakeCString]
    if {[catch {$obj GetEffectivePropStringValue $c $v}]} { return "" }
    return [DboTclHelper_sGetConstCharPtr $v]
}

proc ::pagetool::set_prop {obj name value} {
    $obj SetEffectivePropStringValue [DboTclHelper_sMakeCString $name] [DboTclHelper_sMakeCString $value]
}

proc ::pagetool::pt {obj method st} {
    set p [$obj $method $st]
    return [list [DboTclHelper_sGetCPointX $p] [DboTclHelper_sGetCPointY $p]]
}

proc ::pagetool::props {obj} {
    set d [dict create]
    catch {
        set it [$obj NewEffectivePropsIter [DboState]]
        set n [DboTclHelper_sMakeCString]
        set v [DboTclHelper_sMakeCString]
        set t [DboTclHelper_sMakeDboValueType]
        set e [DboTclHelper_sMakeInt]
        set s [$it NextEffectiveProp $n $v $t $e]
        while {[$s OK] == 1} {
            dict set d [DboTclHelper_sGetConstCharPtr $n] [DboTclHelper_sGetConstCharPtr $v]
            set s [$it NextEffectiveProp $n $v $t $e]
        }
    }
    return $d
}

proc ::pagetool::log {msg} {
    catch {DboState_WriteToSessionLog [DboTclHelper_sMakeCString "PageTool: $msg"]}
}

# ------------------------------------------------------------------ reading

proc ::pagetool::design {} {
    if {[catch {set d [GetActivePMDesign]}] || $d eq "" || $d eq "NULL"} {
        error "請先開啟一個設計（No design is open）"
    }
    return $d
}

proc ::pagetool::tbs {pg st} {
    set l {}
    set it [$pg NewTitleBlocksIter $st]
    set tb [$it NextTitleBlock $st]
    while {$tb != "NULL"} { lappend l $tb; set tb [$it NextTitleBlock $st] }
    catch {delete_DboPageTitleBlocksIter $it}
    return $l
}

# off-page connectors and ports of a page: {object name IREF}
proc ::pagetool::irefs {pg st} {
    set out {}
    catch {
        set it [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]
        set o [$it NextOffPageConnector $st]
        while {$o != "NULL"} {
            lappend out [list $o [cstr $o GetName] [prop $o IREF]]
            set o [$it NextOffPageConnector $st]
        }
        catch {delete_DboPageOffPageConnectorsIter $it}
    }
    catch {
        set it [$pg NewPortsIter $st]
        set o [$it NextPort $st]
        while {$o != "NULL"} {
            lappend out [list $o [cstr $o GetName] [prop $o IREF]]
            set o [$it NextPort $st]
        }
        catch {delete_DboPagePortsIter $it}
    }
    return $out
}

# All pages of the active design:
#   {design path schematics {page dicts}}
# page dict: sch schname pg name tbs num cnt digits rest
proc ::pagetool::read_design {} {
    set design [design]
    set path [cstr $design GetName]
    set st [DboState]
    set pages {}
    set schs {}
    set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set schname [cstr $sch GetName]
        lappend schs $schname
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set name [cstr $pg GetName]
            set tl [tbs $pg $st]
            set num ""; set cnt ""
            if {[llength $tl]} {
                catch {set num [[lindex $tl 0] GetPageNumber $st]}
                catch {set cnt [[lindex $tl 0] GetPageCount $st]}
            }
            set digits ""; set rest $name
            regexp {^(\d+)(.*)$} $name -> digits rest
            lappend pages [dict create sch $sch schname $schname pg $pg name $name tbs $tl num $num cnt $cnt digits $digits rest $rest]
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    # in page-number order
    set keyed {}
    foreach p $pages {
        set k [expr {[dict get $p num] ne "" ? [dict get $p num] : ([dict get $p digits] ne "" ? [scan [dict get $p digits] %d] : 99999)}]
        lappend keyed [list $k [dict get $p name] $p]
    }
    set pages {}
    foreach k [lsort -integer -index 0 [lsort -dictionary -index 1 $keyed]] { lappend pages [lindex $k 2] }
    return [list $design $path $schs $pages]
}

proc ::pagetool::one_schematic {schs} {
    if {[llength $schs] != 1} {
        error "這個設計有 [llength $schs] 個 schematic 資料夾；本工具只處理只有一個 schematic 資料夾的設計"
    }
}

# Problems with the numbering (empty list = clean).
proc ::pagetool::problems {pages} {
    set n [llength $pages]
    set out {}
    set seen [dict create]
    foreach p $pages {
        set name [dict get $p name]
        set num [dict get $p num]
        if {![llength [dict get $p tbs]]} { lappend out "$name：沒有 title block"; continue }
        if {[llength [dict get $p tbs]] > 1} { lappend out "$name：有 [llength [dict get $p tbs]] 個 title block" }
        if {[dict get $p digits] eq ""} { lappend out "$name：頁名沒有頁碼前綴" }
        if {[dict get $p digits] ne "" && [scan [dict get $p digits] %d] != $num} { lappend out "$name：title block Page Number 是 $num" }
        if {[dict get $p cnt] != $n} { lappend out "$name：Page Count 是 [dict get $p cnt]，設計共有 $n 頁" }
        if {$num ne ""} {
            if {[dict exists $seen $num]} { lappend out "頁碼 $num 重複：[dict get $seen $num] 與 $name" } else { dict set seen $num $name }
            if {$num < 1 || $num > $n} { lappend out "$name：頁碼 $num 超出 1～$n" }
        }
    }
    for {set k 1} {$k <= $n} {incr k} { if {![dict exists $seen $k]} { lappend out "沒有任何一頁的頁碼是 $k" } }
    return $out
}

# Intersheet references that point at a page with no connector of that name.
proc ::pagetool::stale_refs {pages} {
    set st [DboState]
    set byNum [dict create]
    set names [dict create]
    foreach p $pages {
        dict set byNum [dict get $p num] [dict get $p name]
        set s {}
        foreach r [irefs [dict get $p pg] $st] { lappend s [string tolower [lindex $r 1]] }
        dict set names [dict get $p name] $s
    }
    set out {}; set total 0
    foreach p $pages {
        foreach r [irefs [dict get $p pg] $st] {
            lassign $r o nm v
            if {$v eq ""} continue
            incr total
            foreach x [split $v ,] {
                set x [string trim $x]
                if {![string is integer -strict $x]} break
                if {![dict exists $byNum $x] || [lsearch -exact [dict get $names [dict get $byNum $x]] [string tolower $nm]] < 0} {
                    lappend out "[dict get $p name]：$nm 指向第 $x 頁（$v）"
                    break
                }
            }
        }
    }
    return [list $total $out]
}

# ------------------------------------------------------------------ changing

proc ::pagetool::width {pages total} {
    set w 3
    foreach p $pages { set w [expr {max($w, [string length [dict get $p digits]])}] }
    return [expr {max($w, [string length $total])}]
}

proc ::pagetool::pname {width number rest} { return [format "%0${width}d%s" $number $rest] }

proc ::pagetool::iref_map {val map} {
    set out {}
    foreach p [split $val ,] {
        set t [string trim $p]
        if {![regexp {^\d+$} $t]} { return [list $val 0] }
        scan $t %d n
        if {[dict exists $map $n]} { set n [dict get $map $n] }
        if {$n ne "" && [lsearch -exact $out $n] < 0} { lappend out $n }
    }
    return [list [join $out ,] 1]
}

proc ::pagetool::find_page {sch name st} {
    set found ""
    set pit [$sch NewPagesIter $st]
    set pg [$pit NextPage $st]
    while {$pg != "NULL"} {
        if {[cstr $pg GetName] eq $name} { set found $pg }
        set pg [$pit NextPage $st]
    }
    catch {delete_DboSchematicPagesIter $pit}
    return $found
}

proc ::pagetool::rename_page {sch pg newname} {
    set old [cstr $pg GetName]
    if {[catch {$sch Rename $pg [DboTclHelper_sMakeCString $newname]} e]} { error "無法把 '$old' 改名為 '$newname'：$e" }
    if {[cstr $pg GetName] ne $newname} { error "'$old' 沒有被改名為 '$newname'" }
}

# entries: dicts  sch pg name tbs old new newname   (old "" = new page)
# Returns stats dict.
proc ::pagetool::apply_changes {design entries total dropped} {
    set st [DboState]
    set notes {}
    # 1. intersheet references
    set map [dict create]
    set amb {}
    foreach e $entries {
        set old [dict get $e old]
        if {$old eq ""} continue
        if {[dict exists $map $old] && [dict get $map $old] ne [dict get $e new]} { lappend amb $old }
        dict set map $old [dict get $e new]
    }
    foreach d $dropped { dict set map $d "" }
    foreach a [lsort -unique $amb] { dict unset map $a; lappend notes "頁碼 $a 原本有多頁使用，指向它的參照未修改" }
    set identity 1
    dict for {k v} $map { if {$k ne $v} { set identity 0 } }
    set nref 0; set unknown 0; set failed 0
    if {!$identity} {
        foreach e $entries {
            set touched 0
            foreach r [irefs [dict get $e pg] $st] {
                lassign $r o nm v
                if {$v eq ""} continue
                lassign [iref_map $v $map] nv known
                if {!$known} { incr unknown; continue }
                if {$nv eq $v} continue
                catch {set_prop $o IREF $nv}
                if {[prop $o IREF] ne $nv} {
                    incr failed
                    if {$failed <= 5} { lappend notes "[dict get $e name] 的 $nm 參照無法從 '$v' 改成 '$nv'" }
                } else { incr nref; set touched 1 }
            }
            if {$touched} { catch {[dict get $e pg] MarkModified} }
        }
    }
    # 2. title blocks
    set ntb 0; set ncnt 0
    foreach e $entries {
        set new [dict get $e new]
        foreach tb [dict get $e tbs] {
            set ch 0
            if {[catch {$tb GetPageNumber $st} v] || $v != $new} { $tb SetPageNumber $new; incr ntb; set ch 1 }
            if {[catch {$tb GetPageCount $st} v] || $v != $total} { $tb SetPageCount $total; incr ncnt; set ch 1 }
            if {$ch} { catch {$tb MarkModified} }
        }
        catch {[dict get $e sch] SetPageNumber [dict get $e pg] $new}
        catch {[dict get $e pg] MarkModified}
    }
    # 3. page names, never two pages with one name at a time
    set used [dict create]
    foreach e $entries { dict set used [dict get $e name] 1 }
    set pending {}
    foreach e $entries { if {[dict get $e name] ne [dict get $e newname]} { lappend pending $e } }
    set nren 0; set tmpn 0
    while {[llength $pending]} {
        set rest {}; set progress 0
        foreach e $pending {
            set new [dict get $e newname]
            if {[dict exists $used $new]} { lappend rest $e; continue }
            rename_page [dict get $e sch] [dict get $e pg] $new
            dict unset used [dict get $e name]
            dict set used $new 1
            incr nren; set progress 1
        }
        set pending $rest
        if {!$progress && [llength $pending]} {
            set e [lindex $pending 0]
            set tmp "~pagetool[incr tmpn]"
            rename_page [dict get $e sch] [dict get $e pg] $tmp
            dict unset used [dict get $e name]
            dict set used $tmp 1
            dict set e name $tmp
            lset pending 0 $e
        }
    }
    foreach e $entries { catch {[dict get $e sch] MarkModified} }
    catch {DboSession_MarkAllLibForSave $::DboSession_s_pDboSession $design}
    catch {UpdateActiveSchematicFrame}
    return [dict create renamed $nren numbers $ntb counts $ncnt irefs $nref unknown $unknown failed $failed notes $notes]
}

# ------------------------------------------------------------------ backup

# Copy of the DSN as last saved, next to it. Returns the copy's path.
proc ::pagetool::backup {path} {
    if {![file exists $path]} { error "找不到設計檔 $path，無法備份" }
    set stamp [clock format [clock seconds] -format %Y%m%d_%H%M%S]
    set root [file rootname $path]
    set copy "${root}_before_pages_$stamp[file extension $path]"
    file copy -force $path $copy
    return $copy
}

proc ::pagetool::is_modified {design} {
    set m 0
    catch {set m [$design IsModified]}
    return [expr {$m ? 1 : 0}]
}

# ------------------------------------------------------------------ new page

proc ::pagetool::size_of {pg} {
    set s ""
    catch {set s "[cstr $pg GetSizeName] [$pg GetPageWidth]x[$pg GetPageHeight]"}
    return $s
}

# The page a new page copies: from the largest group sharing page size and
# title block, the one nearest before the new number.
proc ::pagetool::template_page {pages number} {
    set groups [dict create]
    foreach p $pages {
        if {![llength [dict get $p tbs]]} continue
        dict lappend groups "[size_of [dict get $p pg]]|[cstr [lindex [dict get $p tbs] 0] GetName]" $p
    }
    set best {}
    dict for {k l} $groups { if {[llength $l] > [llength $best]} { set best $l } }
    if {![llength $best]} { error "找不到有 title block 的頁面可以參考" }
    set tpl [lindex $best 0]; set bd 1e9
    foreach p $best {
        set d [expr {abs([dict get $p num] - ($number - 1))}]
        if {$d < $bd} { set bd $d; set tpl $p }
    }
    return $tpl
}

proc ::pagetool::create_page {sch schname newname tpl notesVar} {
    upvar $notesVar notes
    set st [DboState]
    if {[catch {NPage $schname $newname} e]} {
        $sch NewPage $st [DboTclHelper_sMakeCString $newname]
    }
    set pg [find_page $sch $newname $st]
    if {$pg eq ""} { error "新頁 '$newname' 沒有建立成功" }
    set tpg [dict get $tpl pg]
    if {[catch {$pg SetPageSizeInfo [$tpg GetPageWidth] [$tpg GetPageHeight] [$tpg GetPinToPin] [$tpg GetIsMetric]} e]} { lappend notes "頁面大小未複製：$e" }
    catch {$pg SetSizeName [DboTclHelper_sMakeCString [cstr $tpg GetSizeName]]}
    foreach g {BorderDisplayed BorderPrinted GridRefDisplayed GridRefPrinted TitleBlockDisplayed TitleBlockPrinted ANSIGridRefs} {
        catch {$pg Set$g [$tpg Get$g]}
    }
    set ttb [lindex [dict get $tpl tbs] 0]
    set want [cstr $ttb GetName]
    set tloc [pt $ttb GetLocation $st]
    set have [tbs $pg $st]
    if {!([llength $have] == 1 && [cstr [lindex $have 0] GetName] eq $want && [pt [lindex $have 0] GetLocation $st] eq $tloc)} {
        if {[catch {
            OPage $schname $newname
            foreach tb $have { UnSelectAll; SelectObjectById [$tb GetId $st]; Delete }
            OPage $schname [dict get $tpl name]
            UnSelectAll
            SelectObjectById [$ttb GetId $st]
            Copy
            UnSelectAll
            OPage $schname $newname
            set ap [GetActivePage]
            set g [$ap GetPhysicalGranularity]
            Paste [format %.4f [expr {double([lindex $tloc 0]) / $g}]] [format %.4f [expr {double([lindex $tloc 1]) / $g}]]
            UnSelectAll
        } e]} { lappend notes "title block 未複製：$e" }
        set pg [find_page $sch $newname $st]
        set have [tbs $pg $st]
    }
    if {[llength $have] != 1} {
        lappend notes "新頁有 [llength $have] 個 title block"
    } else {
        set tb [lindex $have 0]
        set loc [pt $tb GetLocation $st]
        if {$loc ne $tloc} {
            catch {$tb Move [DboTclHelper_sMakeCPoint [expr {[lindex $tloc 0] - [lindex $loc 0]}] [expr {[lindex $tloc 1] - [lindex $loc 1]}]]}
        }
        set tp [props $ttb]; set np [props $tb]
        dict for {k v} $tp {
            if {[regexp {^(Page |Design |Schematic |Source |Location |Name$|Color$|ID$)} $k]} continue
            if {![dict exists $np $k] || [dict get $np $k] ne $v} { catch {set_prop $tb $k $v} }
        }
    }
    return $pg
}

proc ::pagetool::rest_of {name} {
    set name [string trim $name]
    regexp {^\d{1,4}([_-].*)$} $name -> name
    if {$name eq ""} { error "請輸入新頁的名稱" }
    if {![regexp {^[-_]} $name]} { set name "_$name" }
    return $name
}

# ------------------------------------------------------------------ operations
# Each returns a result dict: title lines notes problems

proc ::pagetool::require_clean {pages} {
    set pr [problems $pages]
    if {[llength $pr]} {
        error "目前的頁碼不一致（[llength $pr] 處），請先執行「重新編號」。第一處：[lindex $pr 0]"
    }
}

proc ::pagetool::preview_insert {number name} {
    lassign [read_design] design path schs pages
    set n [llength $pages]
    if {![string is integer -strict $number] || $number < 1 || $number > $n + 1} { return "頁碼要在 1～[expr {$n + 1}] 之間" }
    if {[catch {set rest [rest_of $name]}]} { return "新頁名稱：（請輸入）" }
    set w [width $pages [expr {$n + 1}]]
    set nn [pname $w $number $rest]
    set moved [expr {$n - $number + 1}]
    set s "新頁名稱：$nn\n第 $number～$n 頁（$moved 頁）往後移一號，總頁數 $n → [expr {$n + 1}]"
    if {[string length $nn] > $::pagetool::maxname} { append s "\n頁名超過 31 個字元，無法建立" }
    return $s
}

proc ::pagetool::do_insert {number name dobackup} {
    lassign [read_design] design path schs pages
    one_schematic $schs
    require_clean $pages
    set n [llength $pages]
    if {![string is integer -strict $number] || $number < 1 || $number > $n + 1} { error "頁碼要在 1～[expr {$n + 1}] 之間（目前共 $n 頁）" }
    set total [expr {$n + 1}]
    set w [width $pages $total]
    set newname [pname $w $number [rest_of $name]]
    if {[string length $newname] > $::pagetool::maxname} { error "頁名 '$newname' 有 [string length $newname] 個字元，Capture 最多 31 個" }
    foreach p $pages { if {[string equal -nocase [dict get $p name] $newname]} { error "已經有一頁叫 '$newname'" } }
    set entries {}; set first ""; set last ""
    foreach p $pages {
        set old [dict get $p num]
        set new [expr {$old >= $number ? $old + 1 : $old}]
        set nn [dict get $p name]
        if {[dict get $p digits] ne ""} { set nn [pname $w $new [dict get $p rest]] }
        if {[string length $nn] > $::pagetool::maxname} { error "'[dict get $p name]' 會變成 '$nn'，超過 31 個字元" }
        if {$nn ne [dict get $p name]} { if {$first eq ""} { set first "[dict get $p name] → $nn" }; set last "[dict get $p name] → $nn" }
        lappend entries [dict create sch [dict get $p sch] pg [dict get $p pg] name [dict get $p name] tbs [dict get $p tbs] old $old new $new newname $nn]
    }
    set bk ""
    if {$dobackup} { set bk [backup $path] }
    set tpl [template_page $pages $number]
    set sch [dict get [lindex $pages 0] sch]
    set schname [dict get [lindex $pages 0] schname]
    set notes {}
    set pg [create_page $sch $schname $newname $tpl notes]
    lappend entries [dict create sch $sch pg $pg name $newname tbs [tbs $pg [DboState]] old "" new $number newname $newname]
    set stats [apply_changes $design $entries $total {}]
    catch {OPage $schname $newname}
    return [finish "已插入 $newname（第 $number 頁），總頁數 $total" $stats $bk [concat $notes [dict get $stats notes]] $first $last "參考頁面：[dict get $tpl name]"]
}

proc ::pagetool::do_renumber {dobackup {deleted {}}} {
    lassign [read_design] design path schs pages
    one_schematic $schs
    set keyed {}
    foreach p $pages {
        set d [dict get $p digits]
        lappend keyed [list [expr {$d eq "" ? 1 : 0}] [expr {$d eq "" ? 0 : [scan $d %d]}] [dict get $p name] $p]
    }
    set keyed [lsort -integer -index 0 [lsort -integer -index 1 [lsort -dictionary -index 2 $keyed]]]
    set total [llength $pages]
    set w [width $pages $total]
    set entries {}; set i 0; set first ""; set last ""
    set have [dict create]; set top $total
    foreach p $pages {
        if {[dict get $p num] ne ""} { dict set have [dict get $p num] 1; set top [expr {max($top, [dict get $p num])}] }
        if {[dict get $p cnt] ne ""} { set top [expr {max($top, [dict get $p cnt])}] }
    }
    foreach k $keyed {
        set p [lindex $k 3]
        incr i
        set nn [dict get $p name]
        if {[dict get $p digits] ne ""} { set nn [pname $w $i [dict get $p rest]] }
        if {[string length $nn] > $::pagetool::maxname} { error "'[dict get $p name]' 會變成 '$nn'，超過 31 個字元" }
        if {$nn ne [dict get $p name]} { if {$first eq ""} { set first "[dict get $p name] → $nn" }; set last "[dict get $p name] → $nn" }
        lappend entries [dict create sch [dict get $p sch] pg [dict get $p pg] name [dict get $p name] tbs [dict get $p tbs] old [dict get $p num] new $i newname $nn]
    }
    set dropped $deleted
    for {set k 1} {$k <= $top} {incr k} { if {![dict exists $have $k] && [lsearch -exact $dropped $k] < 0} { lappend dropped $k } }
    set bk ""
    if {$dobackup} { set bk [backup $path] }
    set stats [apply_changes $design $entries $total $dropped]
    return [finish "已重新編號，總頁數 $total" $stats $bk [dict get $stats notes] $first $last ""]
}

# Contents of a page, for the delete confirmation.
proc ::pagetool::contents {pg} {
    set out {}
    foreach {m label} {GetPartInstCount 零件 GetWireCount 線 GetOffPageConnectorCount off-page GetPortCount port GetGlobalCount 電源符號} {
        set c 0
        if {[catch {set c [$pg $m]}] || ![string is integer -strict $c]} { catch {set c [$pg $m [DboState]]} }
        if {[string is integer -strict $c] && $c > 0} { lappend out "$c 個$label" }
    }
    return [join $out "、"]
}

proc ::pagetool::do_delete {which dobackup} {
    lassign [read_design] design path schs pages
    one_schematic $schs
    require_clean $pages
    if {[llength $pages] < 2} { error "設計只有一頁，不能刪除" }
    set target ""
    set which [string trim $which]
    foreach p $pages { if {[dict get $p name] eq $which} { set target $p } }
    if {$target eq "" && [string is integer -strict $which]} {
        foreach p $pages { if {[dict get $p num] == $which} { set target $p } }
    }
    if {$target eq ""} { error "找不到頁面 '$which'" }
    set name [dict get $target name]
    set number [dict get $target num]
    set bk ""
    if {$dobackup} { set bk [backup $path] }
    delete_page_now $target $pages
    set r [do_renumber 0 [list $number]]
    dict set r title "已刪除 $name（原第 $number 頁），[dict get $r title]"
    dict set r backup $bk
    if {$bk ne ""} {
        set l [dict get $r lines]
        dict set r lines [linsert $l end-2 "備份（上次存檔的版本）：[file nativename $bk]"]
    }
    return $r
}

# Removes one page from the design. Capture crashes if a page is deleted
# while a window shows it, so every schematic window is closed first.
proc ::pagetool::close_views {} {
    set done 0
    foreach c {capCloseAllTabs capCloseChildViews} {
        if {[llength [info commands $c]] || [llength [info procs ::$c]]} {
            if {![catch {$c}]} { set done 1 }
            update
        }
    }
    return $done
}

proc ::pagetool::delete_page_now {target pages} {
    set st [DboState]
    set sch [dict get $target sch]
    set name [dict get $target name]
    close_views
    set open ""
    catch {
        set ap [GetActivePage]
        if {$ap ne "" && $ap ne "NULL"} {
            # 0.7.29: a page window of another design does not stand in the way
            set mine 1
            catch {
                set dap [::orcadai::design_path $ap]
                set dme [lindex [::orcadai::pg_design] 1]
                if {[string tolower [file normalize $dap]] ne [string tolower [file normalize $dme]]} { set mine 0 }
            }
            if {$mine} { set open [cstr $ap GetName] }
        }
    }
    if {$open ne ""} {
        error "頁面視窗沒有關閉（目前開著 $open）。請先關閉所有頁面分頁再刪除"
    }
    set pg [find_page $sch $name $st]
    if {$pg eq ""} { error "找不到頁面 '$name'" }
    set s [$sch DeletePage $pg]
    catch {$sch MarkModified}
    if {[find_page $sch $name $st] ne ""} { error "'$name' 沒有被刪除" }
}

proc ::pagetool::finish {title stats bk notes first last extra} {
    lassign [read_design] design path schs pages
    set pr [problems $pages]
    lassign [stale_refs $pages] nrefs stale
    set lines {}
    lappend lines "修改：頁名 [dict get $stats renamed] 個、Page Number [dict get $stats numbers] 個、Page Count [dict get $stats counts] 個、off-page 頁碼參照 [dict get $stats irefs] 個"
    if {$first ne ""} { lappend lines "改名：$first" ; if {$last ne $first} { lappend lines "　　　… $last" } }
    if {$extra ne ""} { lappend lines $extra }
    if {[dict get $stats unknown]} { lappend lines "有 [dict get $stats unknown] 個參照不是單純的頁碼清單，未修改" }
    if {[dict get $stats failed]} { lappend pr "[dict get $stats failed] 個參照無法修改" }
    if {[llength $pr]} {
        lappend lines "檢查發現 [llength $pr] 個問題："
        foreach x [lrange $pr 0 15] { lappend lines "  $x" }
    } else {
        lappend lines "檢查：每頁的頁名前綴、Page Number、Page Count 一致"
    }
    if {[llength $stale]} {
        lappend lines "有 [llength $stale] 個 off-page 頁碼參照指向沒有該訊號的頁面："
        foreach x [lrange $stale 0 9] { lappend lines "  $x" }
    }
    if {$bk ne ""} { lappend lines "備份（上次存檔的版本）：[file nativename $bk]" }
    lappend lines "尚未存檔：確認無誤再存檔；要復原就關閉設計並選「不存檔」。"
    lappend lines "專案樹的頁名要把 schematic 資料夾收合再展開才會更新。"
    log "$title"
    return [dict create title $title lines $lines notes $notes problems $pr backup $bk]
}

proc ::pagetool::do_check {} {
    lassign [read_design] design path schs pages
    set pr [problems $pages]
    lassign [stale_refs $pages] nrefs stale
    set lines [list "設計：[file tail $path]，共 [llength $pages] 頁，$nrefs 個 off-page 頁碼參照"]
    if {[llength $schs] != 1} { lappend lines "注意：有 [llength $schs] 個 schematic 資料夾，本工具只能修改只有一個的設計" }
    if {[llength $pr]} {
        lappend lines "頁碼不一致：[llength $pr] 處（可用「重新編號」修正）"
        foreach x [lrange $pr 0 30] { lappend lines "  $x" }
    } else { lappend lines "頁碼：每頁的頁名前綴、Page Number、Page Count 一致" }
    if {[llength $stale]} {
        lappend lines "指向錯誤頁面的參照：[llength $stale] 個"
        foreach x [lrange $stale 0 20] { lappend lines "  $x" }
    } else { lappend lines "參照：全部指向有該訊號的頁面" }
    return [dict create title "檢查結果" lines $lines notes {} problems $pr backup ""]
}

# ------------------------------------------------------------------ dialog

proc ::pagetool::show {args} {
    if {[catch {package require Tk 8.6} e]} {
        log "Tk is not available: $e"
        return
    }
    update
    catch {wm withdraw .}
    set w .pagetool
    if {[winfo exists $w]} { wm deiconify $w; raise $w; refresh; return }
    toplevel $w
    wm title $w "頁碼工具 Page Numbering $::pagetool::version"
    catch {wm attributes $w -toolwindow 1}
    catch {SetAppWindowAsParent [GetParent [winfo id $w]]}
    wm resizable $w 1 1
    set f [ttk::frame $w.f -padding 10]
    pack $f -fill both -expand 1

    ttk::label $f.design -text "" -font {TkDefaultFont 10 bold}
    grid $f.design -row 0 -column 0 -columnspan 3 -sticky w -pady {0 8}

    ttk::radiobutton $f.r1 -text "插入頁" -value insert -variable ::pagetool::action -command ::pagetool::mode
    ttk::radiobutton $f.r2 -text "刪除頁" -value delete -variable ::pagetool::action -command ::pagetool::mode
    ttk::radiobutton $f.r3 -text "重新編號" -value renumber -variable ::pagetool::action -command ::pagetool::mode
    ttk::radiobutton $f.r4 -text "檢查" -value check -variable ::pagetool::action -command ::pagetool::mode
    grid $f.r1 $f.r2 $f.r3 $f.r4 -row 1 -sticky w -padx {0 12}

    # insert
    set fi [ttk::labelframe $f.ins -text "插入頁" -padding 8]
    ttk::label $fi.l1 -text "插入在第幾頁："
    ttk::spinbox $fi.num -from 1 -to 9999 -width 6 -textvariable ::pagetool::insNumber -command ::pagetool::preview
    ttk::label $fi.l2 -text "新頁名稱（不含頁碼）："
    ttk::entry $fi.name -width 30 -textvariable ::pagetool::insName
    ttk::label $fi.prev -text "\n\n" -foreground "#1f5fae" -justify left
    grid $fi.l1 $fi.num -sticky w -pady 2
    grid $fi.l2 $fi.name -sticky w -pady 2
    grid $fi.prev -columnspan 2 -sticky w -pady {6 0}
    bind $fi.num <KeyRelease> ::pagetool::preview
    bind $fi.name <KeyRelease> ::pagetool::preview

    # delete
    set fd [ttk::labelframe $f.del -text "刪除頁" -padding 8]
    ttk::label $fd.l1 -text "要刪除的頁（可直接輸入頁碼）："
    ttk::combobox $fd.pages -width 40 -textvariable ::pagetool::delChoice -height 25
    ttk::label $fd.info -text "\n\n" -foreground "#a33" -justify left
    grid $fd.l1 $fd.pages -sticky w -pady 2
    grid $fd.info -columnspan 2 -sticky w -pady {6 0}
    bind $fd.pages <<ComboboxSelected>> ::pagetool::preview
    bind $fd.pages <KeyRelease> ::pagetool::preview

    # renumber / check
    set fr [ttk::labelframe $f.ren -text "說明" -padding 8]
    ttk::label $fr.t -text "" -justify left -wraplength 420
    pack $fr.t -anchor w

    grid $fi -row 2 -column 0 -columnspan 4 -sticky ew -pady 8
    grid $fd -row 2 -column 0 -columnspan 4 -sticky ew -pady 8
    grid $fr -row 2 -column 0 -columnspan 4 -sticky ew -pady 8

    ttk::checkbutton $f.bk -text "執行前備份設計檔（複製到同一資料夾，檔名加 _before_pages_日期時間）" -variable ::pagetool::backup
    grid $f.bk -row 3 -column 0 -columnspan 4 -sticky w

    ttk::frame $f.btn
    ttk::button $f.btn.run -text "執行" -command ::pagetool::run
    ttk::button $f.btn.ref -text "重新讀取" -command ::pagetool::refresh
    ttk::button $f.btn.close -text "關閉" -command [list destroy $w]
    pack $f.btn.close $f.btn.ref $f.btn.run -side right -padx 4
    grid $f.btn -row 4 -column 0 -columnspan 4 -sticky e -pady 8

    text $f.out -width 80 -height 16 -wrap word -relief solid -borderwidth 1 -font {TkFixedFont 9}
    ttk::scrollbar $f.sb -command [list $f.out yview]
    $f.out configure -yscrollcommand [list $f.sb set]
    grid $f.out -row 5 -column 0 -columnspan 4 -sticky nsew
    grid $f.sb -row 5 -column 4 -sticky ns
    grid columnconfigure $f 3 -weight 1
    grid rowconfigure $f 5 -weight 1
    $f.out tag configure title -font {TkDefaultFont 10 bold}
    $f.out tag configure bad -foreground "#b00"

    refresh
}

proc ::pagetool::refresh {} {
    set f .pagetool.f
    if {![winfo exists $f]} return
    if {[catch {read_design} r]} {
        $f.design configure -text $r
        set ::pagetool::pages {}
        return
    }
    lassign $r design path schs pages
    set ::pagetool::pages $pages
    $f.design configure -text "設計：[file tail $path]　共 [llength $pages] 頁"
    $f.ins.num configure -to [expr {[llength $pages] + 1}]
    set items {}
    foreach p $pages { lappend items [dict get $p name] }
    $f.del.pages configure -values $items
    if {[lsearch -exact $items $::pagetool::delChoice] < 0} { set ::pagetool::delChoice "" }
    mode
}

proc ::pagetool::mode {} {
    set f .pagetool.f
    foreach x {ins del ren} { grid remove $f.$x }
    switch $::pagetool::action {
        insert { grid $f.ins }
        delete { grid $f.del }
        renumber {
            grid $f.ren
            $f.ren.t configure -text "依頁名順序把所有頁重新編成 1～N，並同步更新頁名前綴、title block 的 Page Number／Page Count，以及 off-page 頁碼參照。手動新增、刪除或改名頁面之後使用。"
        }
        check {
            grid $f.ren
            $f.ren.t configure -text "只檢查、不修改：頁名前綴、Page Number、Page Count 是否一致，以及 off-page 頁碼參照是否指向有該訊號的頁面。"
        }
    }
    $f.bk configure -state [expr {$::pagetool::action eq "check" ? "disabled" : "normal"}]
    preview
}

# label text padded to three lines, so the buttons below never move
proc ::pagetool::pad3 {t} {
    set n [llength [split $t \n]]
    while {$n < 3} { append t \n; incr n }
    return $t
}

proc ::pagetool::preview {} {
    set f .pagetool.f
    if {![winfo exists $f]} return
    switch $::pagetool::action {
        insert { catch {$f.ins.prev configure -text [pad3 [preview_insert $::pagetool::insNumber $::pagetool::insName]]} }
        delete {
            set t ""
            set ::pagetool::delOk 0
            foreach p $::pagetool::pages {
                set c [string trim $::pagetool::delChoice]
                if {[dict get $p name] eq $c || ([string is integer -strict $c] && [dict get $p num] == $c)} {
                    set c [contents [dict get $p pg]]
                    set t0 "[dict get $p name]："
                    set ::pagetool::delOk 1
                    set n [llength $::pagetool::pages]
                    set t "${t0}第 [dict get $p num] 頁。[expr {$c eq {} ? {空白頁} : "頁面上有 $c，會一併刪除"}]\n刪除後第 [expr {[dict get $p num] + 1}]～$n 頁往前遞補，總頁數 $n → [expr {$n - 1}]"
                }
            }
            if {$t eq "" && [string trim $::pagetool::delChoice] ne ""} { set t "找不到這一頁" }
            $f.del.info configure -text [pad3 $t]
        }
    }
}

proc ::pagetool::say {r} {
    set o .pagetool.f.out
    $o delete 1.0 end
    $o insert end "[dict get $r title]\n" title
    foreach l [dict get $r lines] { $o insert end "$l\n" }
    foreach n [dict get $r notes] { $o insert end "注意：$n\n" bad }
}

proc ::pagetool::run {} {
    set f .pagetool.f
    set o $f.out
    set act $::pagetool::action
    if {$act eq "delete"} {
        if {[string trim $::pagetool::delChoice] eq "" || !$::pagetool::delOk} { tk_messageBox -parent .pagetool -icon warning -title "刪除頁" -message "請先選擇或輸入要刪除的頁"; return }
        set ok [tk_messageBox -parent .pagetool -icon warning -type yesno -default no -title "確認刪除" \
            -message "確定刪除這一頁？\n\n[$f.del.info cget -text]\n\n刪除前會關閉所有開著的頁面分頁；Capture 若詢問是否儲存頁面的修改，請選「是」（只保留在設計中，不會存檔）。\n刪除後只能用「關閉設計不存檔」或備份檔復原。"]
        if {$ok ne "yes"} return
    }
    if {$act ne "check"} {
        if {[catch {lassign [read_design] design path} e] == 0 && [is_modified $design] && $::pagetool::backup} {
            set ok [tk_messageBox -parent .pagetool -icon question -type yesno -default yes -title "尚未存檔" \
                -message "設計有尚未存檔的修改。\n備份檔是「上次存檔」的版本，不含這些修改。\n\n仍要繼續嗎？"]
            if {$ok ne "yes"} return
        }
    }
    $o delete 1.0 end
    $o insert end "執行中…\n"
    . configure -cursor watch
    update
    set err [catch {
        switch $act {
            insert   { set r [do_insert $::pagetool::insNumber $::pagetool::insName $::pagetool::backup] }
            delete   { set r [do_delete $::pagetool::delChoice $::pagetool::backup] }
            renumber { set r [do_renumber $::pagetool::backup] }
            check    { set r [do_check] }
        }
    } msg]
    . configure -cursor ""
    if {$err} {
        $o delete 1.0 end
        $o insert end "沒有完成\n" title
        $o insert end "$msg\n" bad
        log "failed: $msg"
    } else {
        say $r
    }
    refresh
}

# ------------------------------------------------------------------ menu and toolbar

proc ::pagetool::true {args} { return true }
proc ::pagetool::enabled {args} {
    if {[catch {GetActivePMDesign} d] || $d eq "" || $d eq "NULL"} { return false }
    return true
}
proc ::pagetool::bmp {size} {
    return [string map {/ \\} [file join $::pagetool::home icons pagetool_$size.bmp]]
}

proc ::pagetool::uilog {msg} {
    catch {
        set f [open [file join $::env(TEMP) pagetool_ui.log] a]
        puts $f "[clock format [clock seconds] -format {%Y-%m-%d %H:%M:%S}] $msg"
        close $f
    }
}

proc ::pagetool::try_ui {what cmd} {
    if {[catch {uplevel #0 $cmd} r]} { uilog "$what: ERROR $r" } else { uilog "$what: $r" }
}

proc ::pagetool::install_menu {} {
    catch {UnregisterAction "PageToolAction"}
    catch {UnregisterAction "PageToolUpdate"}
    RegisterAction "PageToolAction" "::pagetool::true" "" "::pagetool::show" ""
    RegisterAction "PageToolUpdate" "::pagetool::true" "" "::pagetool::enabled" ""
    # Tools > Page Numbering...
    try_ui menu [list InsertXMLMenu [list [list "Tools" "PageToolMenu"] "" "" [list "action" "Page &Numbering..." "0" "PageToolAction" "PageToolUpdate" "" [bmp 16] [bmp 24] "Insert, delete and renumber pages"] ""]]
}

# Capture 22.1 does not show toolbar buttons added from Tcl (InsertXMLToolbar
# items stay empty), so the tool is reached from Tools > Page Numbering...;
# users can drag that command onto any toolbar with View > Toolbar > Customize.
proc ::pagetool::install_ui {} {
    install_menu
}

# Accessories menu entry (always available as a fallback)
proc ::pagetool::accessory {} {
    catch {AddAccessoryMenu "CaptureMate" "Page Numbering..." "::pagetool::show"}
}
# loaded by the Claude engine (captools.tcl): no menus
if {![info exists ::capturemate_nomenu]} {
    catch {RegisterAction "_cdnCapTclAddPageCustomMenu" "::pagetool::true" "" "::pagetool::accessory" ""}
    catch {RegisterAction "_cdnCapTclAddDesignCustomMenu" "::pagetool::true" "" "::pagetool::accessory" ""}
    ::pagetool::install_ui
}
