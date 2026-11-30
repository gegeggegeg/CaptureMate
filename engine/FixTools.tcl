# FixTools.tcl -- CaptureMate engine 0.7.18
#
# Repair and drawing commands that started as one-off scripts written while
# editing a production design: fix_voltage, fix_nl_color,
# unfix_nl_color, fix_color_refs, fix_bom_props, nc_zero, replace_offpages,
# fix_pwr_circle, rename_sym, fix_hub_alias, and the wire / net name / ground /
# power steps of fix_hub_esd, fix_ds4_pd, fix_gnd_dir and fix_rail_stack.
# Page names, references, coordinates and the design name that were written
# into those scripts are arguments here.
#
# Called through run_engine (RunTools.tcl); registered at the end of this file.
#
#   whole design, "report" (default) or "apply":
#     fix.voltage   ?report|apply? ?NET=VALUE ...?
#     fix.nl_color  ?report|apply? ?design|page|REF REF ...? ?both|nl|fitted?
#     part.color    'REF REF ...' COLOUR ?report|apply?
#     part.props    'REF REF ...'                      (read only)
#     part.set_prop REF NAME VALUE
#   active page, "report" (default) or "apply":
#     page.offpage_style ?report|apply?
#     page.power_style   ?report|apply? ?'FROM FROM'|*? ?CELL?
#     eco.rename_rails   OLD NEW ?report|apply? ?CELL?
#   active page, one object:
#     eco.nc_flag REF 'PIN PIN ...'
#     wire.draw X1 Y1 X2 Y2 ?join?
#     eco.alias X Y NAME          eco.alias_del X Y ?NAME?
#     eco.rename_alias X Y OLD NEW
#     eco.gnd X Y ?NAME? ?join?   eco.power X Y NAME ?CELL? ?join?
#     sym.delete X Y
#
# Every command that changes the design refuses designs outside write_allow,
# reads its result back, and saves nothing. Coordinates are database units
# (1/100 in).

namespace eval ::fix {
    # Values already set (style_profile.tcl is read before this file) are kept.
    # colour index of not-fitted (NL) parts, and Capture's default colour
    variable nl_colour
    variable def_colour
    if {![info exists nl_colour]} { set nl_colour 26 }
    if {![info exists def_colour]} { set def_colour 48 }
    # power symbol of capsym.olb used when the design has none of that name
    variable power_cell
    if {![info exists power_cell]} { set power_cell VCC_CIRCLE }
    # longest list a command returns
    variable max_lines 60
}

# ------------------------------------------------------------------ helpers

proc ::fix::mode {m} {
    switch -nocase -- $m {
        apply { return 1 }
        report - "" { return 0 }
    }
    error "the mode must be report or apply, got '$m'"
}

proc ::fix::ints {args} {
    foreach v $args { if {![string is integer -strict $v]} { error "coordinates are database units (integers), got '$v'" } }
}

# a list given as one argument: separated by spaces or commas
proc ::fix::words {s} {
    set l {}
    foreach w [split [string map {, " "} $s] " "] { if {$w ne ""} { lappend l $w } }
    return $l
}

proc ::fix::clip {lines} {
    variable max_lines
    if {[llength $lines] <= $max_lines} { return $lines }
    return [concat [lrange $lines 0 [expr {$max_lines - 1}]] [list "... [expr {[llength $lines] - $max_lines}] more"]]
}

# Value marks the part as not fitted: NL, NL/10K, NL_10K, "NL 10K"
proc ::fix::is_nl {value} { return [regexp -nocase {^NL([/_ ]|$)} $value] }

# ground rail names, as style_check tells them from supply rails
proc ::fix::is_gnd {name} { return [::orcadai::style::is_gnd $name] }

# "(none)" for an empty string (never through expr: a name that looks like a
# number would be rewritten)
proc ::fix::dash {s} { if {$s eq ""} { return "(none)" }; return $s }

proc ::fix::insts {pg st} {
    set l {}
    set it [$pg NewPartInstsIter $st]
    set i [$it NextPartInst $st]
    while {$i ne "NULL"} { lappend l $i; set i [$it NextPartInst $st] }
    catch {delete_DboPagePartInstsIter $it}
    return $l
}

proc ::fix::wires {pg st} {
    set l {}
    set it [$pg NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w ne "NULL"} { lappend l $w; set w [$it NextWire $st] }
    catch {delete_DboPageWiresIter $it}
    return $l
}

# {found name value} of the user property called $want (case ignored)
proc ::fix::uprop {obj st want} {
    if {[catch {set it [$obj NewUserPropsIter $st]}]} { return [list 0 "" ""] }
    set r [list 0 "" ""]
    set u [$it NextUserProp $st]
    while {$u ne "NULL"} {
        set n [DboTclHelper_sMakeCString]; set v [DboTclHelper_sMakeCString]
        catch {$u GetName $n; $u GetStringValue $v}
        if {[string equal -nocase [DboTclHelper_sGetConstCharPtr $n] $want]} {
            set r [list 1 [DboTclHelper_sGetConstCharPtr $n] [DboTclHelper_sGetConstCharPtr $v]]
            break
        }
        set u [$it NextUserProp $st]
    }
    catch {delete_DboUserPropsIter $it}
    return $r
}

# every user property of an object as {name value ...}
proc ::fix::uprops {obj st} {
    set out {}
    if {[catch {set it [$obj NewUserPropsIter $st]}]} { return $out }
    set u [$it NextUserProp $st]
    while {$u ne "NULL"} {
        set n [DboTclHelper_sMakeCString]; set v [DboTclHelper_sMakeCString]
        catch {$u GetName $n; $u GetStringValue $v}
        lappend out [DboTclHelper_sGetConstCharPtr $n] [DboTclHelper_sGetConstCharPtr $v]
        set u [$it NextUserProp $st]
    }
    catch {delete_DboUserPropsIter $it}
    return $out
}

# design, path and pages ({sch schname pg name ...} dicts) of the active design
proc ::fix::dscan {apply} {
    lassign [::orcadai::pg_scan] design path schs pages
    if {$apply} { ::orcadai::pg_guard $path }
    return [list $design $path $pages]
}

# after edits made straight in the database: mark what was touched
proc ::fix::mark {design pages names} {
    set seen {}
    foreach p $pages {
        if {[lsearch -exact $names [dict get $p name]] < 0} continue
        catch {[dict get $p pg] MarkModified}
        if {[lsearch -exact $seen [dict get $p schname]] < 0} {
            lappend seen [dict get $p schname]
            catch {[dict get $p sch] MarkModified}
        }
    }
    if {[llength $names]} {
        catch {$design MarkModified}
        catch {DboSession_MarkAllLibForSave $::DboSession_s_pDboSession $design}
    }
}

# Pins whose net differs between two ::orcadai::all_pins lists.
# Returns {moved merged}: moved = every change (automatic names that were only
# renumbered are left out); merged = pins that went from one named net to
# another named net, i.e. two nets were joined.
proc ::fix::netdiff {before after} {
    array set was {}
    foreach b $before { set was([lindex $b 0]) [lindex $b 1] }
    set moved {}; set merged {}
    foreach a $after {
        set key [lindex $a 0]; set net [lindex $a 1]
        if {![info exists was($key)]} continue
        set old $was($key)
        if {$old eq $net} continue
        if {[::orcadai::is_auto_net $old] && [::orcadai::is_auto_net $net]} continue
        regsub {@-?\d+,-?\d+\.} $key . short
        if {[lsearch -exact $moved "$short [dash $old]->[dash $net]"] >= 0} continue
        lappend moved "$short [dash $old]->[dash $net]"
        if {$old ne "" && $net ne "" && ![::orcadai::is_auto_net $old] && ![::orcadai::is_auto_net $net]} {
            lappend merged "$short $old->$net"
        }
    }
    return [list $moved $merged]
}

# pins, wires and net names of the page, to compare before and after an edit
proc ::fix::state {page st} {
    return [list [::orcadai::all_pins $page $st] [::orcadai::page_wires $page $st] [all_aliases $page $st]]
}

# {moved merged} between two states. On top of netdiff (pins), two nets count
# as joined when a wire went from one named net to another, or when a net name
# written on a wire is no longer the net of that wire: both also catch nets
# that have no pin on this page.
proc ::fix::changes {before after} {
    lassign $before pb wb ab
    lassign $after pa wa aa
    lassign [netdiff $pb $pa] moved merged
    array set was {}
    foreach w $wb { set was([lindex $w 0]) [lindex $w 5] }
    array set now {}
    foreach w $wa {
        lassign $w id x1 y1 x2 y2 net
        set now($id) $net
        if {![info exists was($id)]} continue
        set old $was($id)
        if {$old eq "" || $net eq "" || [string equal -nocase $old $net]} continue
        if {[::orcadai::is_auto_net $old] || [::orcadai::is_auto_net $net]} continue
        lappend merged "wire ($x1,$y1)-($x2,$y2) $old->$net"
    }
    # net names that already disagreed with their wire before the edit are not ours
    array set pre {}
    foreach a $ab {
        lassign $a obj name loc aid wid
        if {[info exists was($wid)] && ![string equal -nocase $name $was($wid)]} { set pre($aid) 1 }
    }
    foreach a $aa {
        lassign $a obj name loc aid wid
        if {![info exists now($wid)] || [info exists pre($aid)]} continue
        if {![string equal -nocase $name $now($wid)]} { lappend merged "net name '$name' at ([join $loc ,]) is now on net '$now($wid)'" }
    }
    return [list $moved [lsort -unique $merged]]
}

proc ::fix::moved_text {moved} {
    if {![llength $moved]} { return "no pin changed net" }
    return "pins that changed net ([llength $moved]): [join [lrange $moved 0 19] {, }][expr {[llength $moved] > 20 ? { ...} : {}}]"
}

# the one wire of the page running through (x,y): {id x1 y1 x2 y2 net}
proc ::fix::wire_through {page st x y} {
    set hits {}
    foreach w [::orcadai::page_wires $page $st] {
        lassign $w id x1 y1 x2 y2 wn
        if {[::orcadai::on_seg $x $y $x1 $y1 $x2 $y2]} { lappend hits $w }
    }
    if {![llength $hits]} { error "no wire through ($x,$y)" }
    if {[llength $hits] > 1} {
        set l {}
        foreach w $hits { lappend l "([join [lrange $w 1 4] ,]) [lindex $w 5]" }
        error "[llength $hits] wires meet at ($x,$y): [join $l {; }]; give a point inside one of them"
    }
    return [lindex $hits 0]
}

# net of the wire with these end points now ("" = the wire is gone)
proc ::fix::wire_net {page st x1 y1 x2 y2} {
    foreach w [::orcadai::page_wires $page $st] {
        lassign $w id a1 b1 a2 b2 wn
        if {($a1 == $x1 && $b1 == $y1 && $a2 == $x2 && $b2 == $y2) || ($a1 == $x2 && $b1 == $y2 && $a2 == $x1 && $b2 == $y1)} { return $wn }
    }
    return ""
}

# every net name written on the page: {object name {x y} id wire-id} each
proc ::fix::all_aliases {page st} {
    set out {}
    foreach w [wires $page $st] {
        set wid [$w GetId $st]
        set ait [$w NewAliasesIter $st]
        set a [$ait NextAlias $st]
        while {$a ne "NULL"} {
            lappend out [list $a [::orcadai::cstr $a GetName] [::orcadai::pt $a GetLocation $st] [$a GetId $st] $wid]
            set a [$ait NextAlias $st]
        }
        catch {delete_DboWireAliasesIter $ait}
    }
    return $out
}

# net names written on the wire with this id
proc ::fix::aliases_of {page st wid} {
    set out {}
    foreach a [all_aliases $page $st] { if {[lindex $a 4] == $wid} { lappend out $a } }
    return $out
}

# net names called $name (case ignored) on the wire with these end points
proc ::fix::named_on {page st x1 y1 x2 y2 name} {
    set wid ""
    foreach w [::orcadai::page_wires $page $st] {
        lassign $w id a1 b1 a2 b2
        if {($a1 == $x1 && $b1 == $y1 && $a2 == $x2 && $b2 == $y2) || ($a1 == $x2 && $b1 == $y2 && $a2 == $x1 && $b2 == $y1)} { set wid $id }
    }
    set out {}
    if {$wid eq ""} { return $out }
    foreach a [all_aliases $page $st] {
        if {[lindex $a 4] == $wid && [string equal -nocase [lindex $a 1] $name]} { lappend out $a }
    }
    return $out
}

# does the symbol point up / down: where its connection point sits in its box
proc ::fix::points {hot bbox} {
    lassign $hot hx hy
    lassign $bbox x0 y0 x1 y1
    set mid [expr {($y0 + $y1) / 2.0}]
    return [expr {$hy > $mid ? "up" : $hy < $mid ? "down" : "sideways"}]
}

# Paste the clipboard (one power / ground symbol) so that its connection point
# lands on (x,y). Returns the new symbol as ::orcadai::symbols lists it.
proc ::fix::paste_clip {page st x y} {
    set symB {}
    foreach s [::orcadai::symbols $page $st] { lappend symB [lindex $s 2] }
    UnSelectAll
    Paste [::orcadai::uu $page $x] [::orcadai::uu $page $y]
    UnSelectAll
    set new [::orcadai::new_symbol $page $st $symB]
    lassign [lindex $new 4] sx sy
    if {$sx != $x || $sy != $y} {
        delete_id [lindex $new 2]
        Paste [::orcadai::uu $page [expr {2 * $x - $sx}]] [::orcadai::uu $page [expr {2 * $y - $sy}]]
        UnSelectAll
        set new [::orcadai::new_symbol $page $st $symB]
        lassign [lindex $new 4] sx sy
        if {$sx != $x || $sy != $y} {
            delete_id [lindex $new 2]
            error "the copied symbol landed at ($sx,$sy), expected ($x,$y); removed"
        }
    }
    return $new
}

# Copy the power / ground symbol with this id (on this page) to (x,y).
proc ::fix::paste_symbol {page st src x y} {
    UnSelectAll; SelectObjectById $src; Copy; UnSelectAll
    return [paste_clip $page $st $x $y]
}

# a free spot near the top right corner where a symbol can be prepared
proc ::fix::park_spot {page st} {
    set box [::orcadai::page_box $page]
    if {$box eq ""} { error "the page extent cannot be read" }
    lassign $box W H
    foreach py {60 120 180 240 300} {
        foreach dx {300 400 500 200 600} {
            set px [expr {$W - $dx}]
            if {[::orcadai::occupied $page $st [expr {$px - 40}] [expr {$py - 40}] [expr {$px + 40}] [expr {$py + 40}]] eq ""} { return [list $px $py] }
        }
    }
    error "no free place near the top right corner of the page to prepare the symbol"
}

# A copy of an existing power symbol, renamed and turned, with its connection
# point on (x,y): same drawing, colour and text style as the source.
#   src   {id} of a symbol on this page, or {id schematic page} on another page
#   rot   rotation wanted ("" = as the source)
#   kill  id of a symbol on this page to delete just before the copy is put on
#         (x,y): the symbol being replaced
# The copy is prepared in a free corner (named and turned there) and then
# moved, so Capture works out the nets with the final name. Until the symbol
# to replace is deleted, a failure leaves the page as it was.
proc ::fix::clone_global {page st src name x y {rot ""} {kill ""}} {
    lassign $src sid sch pname
    set here [::orcadai::cstr $page GetName]
    if {$pname ne "" && $pname ne $here} {
        set heresch [::orcadai::srv::schematic_of $here]
        OPage $sch $pname
        UnSelectAll; SelectObjectById $sid; Copy; UnSelectAll
        OPage $heresch $here
    } else {
        UnSelectAll; SelectObjectById $sid; Copy; UnSelectAll
    }
    lassign [park_spot $page $st] px py
    set t [paste_clip $page $st $px $py]
    set tid [lindex $t 2]
    set killed 0
    if {[catch {
        set g [global_obj $page $st $tid]
        if {$g eq ""} { error "the prepared copy cannot be found again" }
        if {[lindex $g 1] ne $name} {
            set obj [lindex $g 0]
            $obj SetName [DboTclHelper_sMakeCString $name]
            catch {$obj MarkModified}
            if {[::orcadai::cstr $obj GetName] ne $name} { error "Capture did not take the name '$name' on the copy" }
        }
        if {$rot ne ""} {
            for {set i 0} {$i < 3} {incr i} {
                if {[lindex [global_obj $page $st $tid] 4] == $rot} break
                UnSelectAll; SelectObjectById $tid; Rotate; UnSelectAll
            }
            if {[lindex [global_obj $page $st $tid] 4] != $rot} { error "could not turn the copy to rotation $rot" }
        }
        UnSelectAll; SelectObjectById $tid; Copy; UnSelectAll
        if {$kill ne ""} { delete_id $kill; set killed 1 }
        set new [paste_clip $page $st $x $y]
        if {[lindex $new 1] ne $name} { delete_id [lindex $new 2]; error "the copy at ($x,$y) is called '[lindex $new 1]', not '$name'; removed" }
    } e]} {
        catch {delete_id $tid}
        if {$killed} { error "$e (the symbol being replaced is already deleted: Undo in Capture)" }
        error $e
    }
    delete_id $tid
    return $new
}

# the page's power / ground symbol with this id, as ::fix::globals lists it
proc ::fix::global_obj {page st id} {
    foreach g [globals $page $st] { if {[lindex $g 2] == $id} { return $g } }
    return ""
}

# A supply symbol called $name on another page of the design whose cell is
# acceptable: {id schematic page}, or "" when the design has none.
# accept: list of cells ("" = any cell); reject: cells not to take.
proc ::fix::design_global {name here accept reject} {
    lassign [::orcadai::pg_scan] design path schs pages
    set st [DboState]
    foreach p $pages {
        if {[dict get $p name] eq $here} continue
        set hit ""
        catch {
            foreach g [globals [dict get $p pg] $st] {
                lassign $g obj nm id hot r c
                if {$nm ne $name || $c eq ""} continue
                if {[llength $accept] && [lsearch -exact $accept $c] < 0} continue
                if {[lsearch -exact $reject $c] >= 0} continue
                set hit [list $id [dict get $p schname] [dict get $p name]]
                break
            }
        }
        if {$hit ne ""} { return $hit }
    }
    return ""
}

proc ::fix::delete_id {id} {
    UnSelectAll
    SelectObjectById $id
    Delete
    UnSelectAll
}

# ------------------------------------------------- Voltage property of rails

# Voltage a rail name states: +V3.3_DUAL -> 3.3, +V12_PSU -> 12, +5V_USB -> 5.
# "" = the name states none; "?" = a bare 3 (+V3_...), which is used for both
# 3 V and 3.3 V rails and so is never set without an explicit NET=VALUE.
proc ::fix::name_volts {net} {
    if {![regexp {^\+V?(\d+(?:\.\d+)?)} $net -> v]} { return "" }
    if {$v eq "3"} { return "?" }
    return $v
}

proc ::fix::same_volts {a b} {
    if {[string is double -strict $a] && [string is double -strict $b]} { return [expr {$a == $b}] }
    return [string equal $a $b]
}

# Wires that carry a "Voltage" property on a rail whose name states another
# voltage get the value of the name. Wires without the property are not
# touched. NET=VALUE sets a rail the name does not settle, or overrules it.
proc ::fix::voltage {{mode report} args} {
    if {[string first = $mode] > 0} { set args [linsert $args 0 $mode]; set mode report }
    set apply [mode $mode]
    set over [dict create]
    foreach a $args {
        foreach item [words $a] {
            if {![regexp {^(.+)=(\d+(?:\.\d+)?)$} $item -> n v]} { error "give a rail as NET=VALUE (e.g. +V3_DUAL_GPIO=3.3), got '$item'" }
            dict set over $n $v
        }
    }
    lassign [dscan $apply] design path pages
    set st [DboState]
    set todo 0; set done 0; set fail 0; set ok 0
    set sum [dict create]; set amb [dict create]; set errs {}; set hitpages {}
    foreach p $pages {
        set pg [dict get $p pg]; set pname [dict get $p name]
        if {[catch {
            foreach w [wires $pg $st] {
                set nn [::orcadai::cstr $w GetNetName]
                if {$nn eq ""} { catch {set nn [::orcadai::cstr [$w GetNet $st] GetNetName]} }
                if {[dict exists $over $nn]} { set new [dict get $over $nn] } else { set new [name_volts $nn] }
                if {$new eq ""} continue
                lassign [uprop $w $st Voltage] found pn old
                if {!$found} continue
                if {$new eq "?"} {
                    if {![same_volts $old 3] && ![same_volts $old 3.3]} { dict incr amb "$nn (Voltage=$old)" }
                    continue
                }
                if {[same_volts $old $new]} { incr ok; continue }
                incr todo
                set key "$nn  $old -> $new"
                if {$apply} {
                    set rc [catch {$w SetEffectivePropStringValue [DboTclHelper_sMakeCString $pn] [DboTclHelper_sMakeCString $new]} e]
                    set now [lindex [uprop $w $st Voltage] 2]
                    if {!$rc && [same_volts $now $new]} {
                        incr done
                        if {[lsearch -exact $hitpages $pname] < 0} { lappend hitpages $pname }
                    } else {
                        incr fail
                        set key "FAILED $nn on $pname: still $now"
                    }
                }
                dict incr sum $key
            }
        } e]} { lappend errs "$pname: $e" }
    }
    if {$apply} { mark $design $pages $hitpages }
    set out {}
    dict for {k n} $sum { lappend out "  $k  ($n wire(s))" }
    set r "fix.voltage [expr {$apply ? {apply} : {report}}]: $todo wire(s) differ from the rail name"
    if {$apply} { append r ", $done set, $fail failed" }
    append r "; $ok already right"
    if {[llength $out]} { append r "\n[join [clip [lsort $out]] \n]" }
    if {[dict size $amb]} {
        set l {}
        dict for {k n} $amb { lappend l "$k x$n" }
        append r "\nnot decided by the name (3 V or 3.3 V), give NET=VALUE: [join [lsort $l] {, }]"
    }
    if {[llength $errs]} { append r "\npages that could not be read: [join $errs {; }]" }
    if {$apply && $done} { append r "\nnothing is saved" }
    return $r
}

# --------------------------------------------------------- colour of parts

# Symbol colour and the colour of the displayed Value of one part.
# from "" = whatever it is now. Returns {did failed}: did = list of
# "symbol a->b" / "value a->b" that were (or would be) changed.
proc ::fix::recolour {inst st from to apply} {
    set did {}; set failed 0
    set pl [DboPartInstToDboPlacedInst $inst]
    set c [$pl GetColor $st]
    if {$c != $to && ($from eq "" || $c == $from)} {
        if {$apply} {
            $pl SetColor $to
            if {[$pl GetColor $st] != $to} { incr failed }
        }
        lappend did "symbol $c->$to"
    }
    set dit [$inst NewDisplayPropsIter $st]
    set dp [$dit NextProp $st]
    while {$dp ne "NULL"} {
        set n [DboTclHelper_sMakeCString]
        catch {$dp GetName $n}
        if {[DboTclHelper_sGetConstCharPtr $n] eq "Value"} {
            set c [$dp GetColor $st]
            if {$c != $to && ($from eq "" || $c == $from)} {
                if {$apply} {
                    $dp SetColor $to
                    if {[$dp GetColor $st] != $to} { incr failed }
                }
                lappend did "value $c->$to"
            }
        }
        set dp [$dit NextProp $st]
    }
    catch {delete_DboDisplayPropsIter $dit}
    if {$apply && [llength $did]} { catch {$inst MarkModified} }
    return [list $did $failed]
}

# Not-fitted parts drawn in the default colour become the NL colour; fitted
# parts still drawn in the NL colour go back to the default colour. Parts in
# any other colour are left alone.
# scope: design (default) | page (the active page) | references
# which: both (default) | nl (only not-fitted parts -> NL colour) | fitted
#        (only fitted parts in the NL colour -> default)
proc ::fix::nl_color {{mode report} {scope design} {which both}} {
    variable nl_colour; variable def_colour
    set apply [mode $mode]
    if {$which ni {both nl fitted}} { error "the last argument is both, nl or fitted, got '$which'" }
    lassign [dscan $apply] design path pages
    set st [DboState]
    set only {}; set onepage ""
    switch -nocase -- $scope {
        design - "" {}
        page {
            if {[catch {set ap [GetActivePage]}] || $ap eq "" || $ap eq "NULL"} { error "scope page: no schematic page is active (give the page name to run_engine)" }
            set onepage [::orcadai::cstr $ap GetName]
        }
        default { set only [words $scope] }
    }
    set lines {}; set parts 0; set fail 0; set hitpages {}; set seen {}; set errs {}
    foreach p $pages {
        set pg [dict get $p pg]; set pname [dict get $p name]
        if {$onepage ne "" && $pname ne $onepage} continue
        if {[catch {
            foreach inst [insts $pg $st] {
                set ref [::orcadai::cstr $inst GetReference]
                if {[llength $only]} {
                    if {[lsearch -exact $only $ref] < 0} continue
                    if {[lsearch -exact $seen $ref] < 0} { lappend seen $ref }
                }
                set val [::orcadai::prop $inst Value]
                if {[is_nl $val]} { set from $def_colour; set to $nl_colour; set what "not fitted" } else { set from $nl_colour; set to $def_colour; set what "fitted" }
                if {($which eq "nl" && $what eq "fitted") || ($which eq "fitted" && $what eq "not fitted")} continue
                lassign [recolour $inst $st $from $to $apply] did f
                if {![llength $did]} continue
                incr parts; incr fail $f
                if {[lsearch -exact $hitpages $pname] < 0} { lappend hitpages $pname }
                lappend lines "  $pname  $ref  $val ($what): [join $did {, }][expr {$f ? {  FAILED} : {}}]"
            }
        } e]} { lappend errs "$pname: $e" }
    }
    if {$apply} { mark $design $pages $hitpages }
    set r "fix.nl_color [expr {$apply ? {apply} : {report}}]: $parts part(s) [expr {$apply ? {changed} : {to change}}] (NL colour $nl_colour, default $def_colour)"
    if {$apply} { append r ", $fail colour(s) not taken" }
    if {[llength $lines]} { append r "\n[join [clip $lines] \n]" }
    if {[llength $only]} {
        set miss {}
        foreach x $only { if {[lsearch -exact $seen $x] < 0} { lappend miss $x } }
        if {[llength $miss]} { append r "\nnot found in the design: [join $miss {, }]" }
    }
    if {[llength $errs]} { append r "\npages that could not be read: [join $errs {; }]" }
    if {$apply && $parts} { append r "\nnothing is saved" }
    return $r
}

# Symbol and Value colour of the listed parts, whatever they are now.
proc ::fix::part_color {refs colour {mode report}} {
    set apply [mode $mode]
    set refs [words $refs]
    if {![llength $refs]} { error "give at least one reference" }
    if {![string is integer -strict $colour] || $colour < 0 || $colour > 255} { error "the colour is Capture's colour index (0..255), got '$colour'" }
    lassign [dscan $apply] design path pages
    set st [DboState]
    set lines {}; set fail 0; set hitpages {}; set seen {}
    foreach p $pages {
        set pg [dict get $p pg]; set pname [dict get $p name]
        foreach inst [insts $pg $st] {
            set ref [::orcadai::cstr $inst GetReference]
            if {[lsearch -exact $refs $ref] < 0} continue
            if {[lsearch -exact $seen $ref] < 0} { lappend seen $ref }
            lassign [recolour $inst $st "" $colour $apply] did f
            incr fail $f
            if {[llength $did] && [lsearch -exact $hitpages $pname] < 0} { lappend hitpages $pname }
            if {[llength $did]} { set what [join $did {, }] } else { set what "already $colour" }
            lappend lines "  $pname  $ref  [::orcadai::prop $inst Value]: $what[expr {$f ? {  FAILED} : {}}]"
        }
    }
    if {$apply} { mark $design $pages $hitpages }
    set r "part.color [expr {$apply ? {apply} : {report}}] colour $colour: [llength $seen] of [llength $refs] reference(s) found"
    if {$apply} { append r ", $fail colour(s) not taken" }
    if {[llength $lines]} { append r "\n[join [clip $lines] \n]" }
    set miss {}
    foreach x $refs { if {[lsearch -exact $seen $x] < 0} { lappend miss $x } }
    if {[llength $miss]} { append r "\nnot found in the design: [join $miss {, }]" }
    return $r
}

# ------------------------------------------------------- properties of parts

# Every property of the listed parts (read only).
proc ::fix::part_props {refs} {
    set refs [words $refs]
    if {![llength $refs]} { error "give at least one reference" }
    if {[llength $refs] > 10} { error "at most 10 references at a time" }
    lassign [dscan 0] design path pages
    set st [DboState]
    set out {}; set seen {}
    foreach p $pages {
        foreach inst [insts [dict get $p pg] $st] {
            set ref [::orcadai::cstr $inst GetReference]
            if {[lsearch -exact $refs $ref] < 0} continue
            lappend seen $ref
            lappend out "## $ref on [dict get $p name]"
            foreach k {Value Part_Number {PCB Footprint} Description Manufacture_Part_Number} {
                lappend out "  $k = [::orcadai::prop $inst $k]"
            }
            foreach {k v} [uprops $inst $st] { lappend out "  (user) $k = $v" }
        }
    }
    set miss {}
    foreach x $refs { if {[lsearch -exact $seen $x] < 0} { lappend miss $x } }
    if {[llength $miss]} { lappend out "not found in the design: [join $miss {, }]" }
    return [join $out \n]
}

# Write one property of a part (every section carrying that reference). Only a
# property the part already has; references and section letters are not
# properties to change here.
proc ::fix::part_set_prop {ref name value} {
    if {[lsearch -exact -nocase {Reference {Part Reference} Designator} $name] >= 0} {
        error "'$name' is not changed with part.set_prop"
    }
    lassign [dscan 1] design path pages
    set st [DboState]
    set lines {}; set fail 0; set hitpages {}; set found {}
    foreach p $pages {
        foreach inst [insts [dict get $p pg] $st] {
            if {[::orcadai::cstr $inst GetReference] ne $ref} continue
            set old [::orcadai::prop $inst $name]
            if {$old eq "" && ![lindex [uprop $inst $st $name] 0]} {
                error "$ref on [dict get $p name] has no property '$name' (see part.props $ref); nothing changed"
            }
            lappend found [list [dict get $p name] $inst $old]
        }
    }
    if {![llength $found]} { error "part $ref not found in the design" }
    foreach f $found {
        lassign $f pname inst old
        ::orcadai::set_prop $inst $name $value
        set now [::orcadai::prop $inst $name]
        if {$now ne $value} { incr fail }
        catch {$inst MarkModified}
        if {[lsearch -exact $hitpages $pname] < 0} { lappend hitpages $pname }
        lappend lines "  $pname  $ref  $name: '$old' -> '$now'[expr {$now ne $value ? {  FAILED} : {}}]"
    }
    mark $design $pages $hitpages
    if {$fail} { error "VERIFY FAILED: $fail of [llength $lines] not written\n[join $lines \n]" }
    return "OK part.set_prop: [llength $lines] instance(s)\n[join $lines \n]\nnothing is saved"
}

# ------------------------------------------------------------- no-connect

# Set the no-connect flag in the database on pins a marker cannot be placed
# on (zero-length pins of mounting holes and the like). Pins on a net are
# skipped.
proc ::fix::nc_flag {ref pins} {
    lassign [::eco::ctx] st page
    set pins [words $pins]
    if {![llength $pins]} { error "give at least one pin number" }
    set out {}; set n 0
    set found {}
    foreach pn $pins { lappend found [concat [list $pn] [::orcadai::find_pin $page $ref $pn $st]] }
    foreach f $found {
        lassign $f pn inst p
        set net [::orcadai::netname $p $st]
        if {$net ne ""} { lappend out "$ref.$pn is on net $net: skipped"; continue }
        if {[$p GetIsNoConnect $st]} { lappend out "$ref.$pn already no-connect"; continue }
        catch {$p SetIsNoConnect 1 $st}
        catch {$p SetIsNoConnect 1}
        catch {$inst MarkModified}
        if {[$p GetIsNoConnect $st]} { incr n; lappend out "$ref.$pn no-connect set" } else { lappend out "$ref.$pn NOT set" }
    }
    if {$n} { catch {$page MarkModified} }
    return "eco.nc_flag: $n pin(s) set\n[join $out \n]"
}

# ------------------------------------------- off-page symbols of the design

proc ::fix::offpage_dir_of {sym} {
    set s [string toupper $sym]
    if {[string match *BI* $s] || [string match *-RL* $s]} { return bi }
    if {$s eq "OFFPAGELEFT-L" || [string match *IN* $s] || [string match *-I $s]} { return in }
    if {$s eq "OFFPAGELEFT-R" || [string match *OUT* $s] || [string match *-O $s]} { return out }
    return ""
}

# off-page connectors of a page: {id name symbol {hotspot} {bbox}} each
proc ::fix::offpages {pg st} {
    set out {}
    set it [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]
    set o [$it NextOffPageConnector $st]
    while {$o ne "NULL"} {
        lappend out [list [$o GetId $st] [::orcadai::cstr $o GetName] [::orcadai::cstr $o GetSourceSymbolName] [::orcadai::pt $o GetOffsetHotSpot $st] [::orcadai::bbox_of $o $st]]
        set o [$it NextOffPageConnector $st]
    }
    catch {delete_DboPageOffPageConnectorsIter $it}
    return $out
}

proc ::fix::offpage_obj {pg st id} {
    set hit ""
    set it [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]
    set o [$it NextOffPageConnector $st]
    while {$o ne "NULL"} {
        if {[$o GetId $st] == $id} { set hit $o; break }
        set o [$it NextOffPageConnector $st]
    }
    catch {delete_DboPageOffPageConnectorsIter $it}
    return $hit
}

proc ::fix::offpage_new {pg st before} {
    set n {}
    foreach o [offpages $pg $st] { if {[lsearch -exact $before [lindex $o 0]] < 0} { lappend n $o } }
    if {[llength $n] != 1} { error "expected 1 new off-page connector, found [llength $n]" }
    return [lindex $n 0]
}

# is the body left or right of the connection point
proc ::fix::side_of {hot bbox} {
    lassign $hot hx hy
    lassign $bbox x1 y1 x2 y2
    return [expr {($x1 + $x2) / 2.0 < $hx ? "left" : "right"}]
}

# paste the clipboard so that the connector's connection point lands on (x,y)
proc ::fix::offpage_paste {pg st x y} {
    set page [GetActivePage]
    set before {}
    foreach o [offpages $pg $st] { lappend before [lindex $o 0] }
    UnSelectAll
    Paste [::orcadai::uu $page $x] [::orcadai::uu $page $y]
    UnSelectAll
    set n [offpage_new $pg $st $before]
    lassign [lindex $n 3] sx sy
    if {$sx != $x || $sy != $y} {
        delete_id [lindex $n 0]
        Paste [::orcadai::uu $page [expr {2 * $x - $sx}]] [::orcadai::uu $page [expr {2 * $y - $sy}]]
        UnSelectAll
        set n [offpage_new $pg $st $before]
        lassign [lindex $n 3] sx sy
        if {$sx != $x || $sy != $y} {
            delete_id [lindex $n 0]
            error "pasted connector landed at ($sx,$sy), expected ($x,$y)"
        }
    }
    return $n
}

# Give the off-page connectors of the active page the symbols the rest of the
# design uses (input OFFPAGELEFT-L, output OFFPAGELEFT-R, two-way OFFPAGE
# BI-DIRECTIONAL, which no library has and is copied from another page). Each
# keeps its name, connection point and the side its body is on; the direction
# is read from the old symbol's name.
proc ::fix::offpage_style {{mode report}} {
    set apply [mode $mode]
    set st [DboState]
    lassign [dscan $apply] design path pages
    set here [::orcadai::cstr [GetActivePage] GetName]
    set me ""
    foreach p $pages { if {[dict get $p name] eq $here} { set me $p } }
    if {$me eq ""} { error "the active page '$here' is not in the active design" }
    catch {::orcadai::style::learn ""}
    set pg [dict get $me pg]; set sch [dict get $me schname]
    # a two-way connector on another page to copy
    set bisrc ""
    foreach p $pages {
        if {$bisrc ne ""} break
        if {[dict get $p name] eq $here} continue
        foreach o [offpages [dict get $p pg] $st] {
            if {[lindex $o 2] eq "OFFPAGE BI-DIRECTIONAL"} { set bisrc [list [dict get $p schname] [dict get $p name] [lindex $o 0]]; break }
        }
    }
    set lines {}; set done 0; set skip 0; set fail 0
    set pinsB [::orcadai::all_pins $pg $st]
    foreach o [offpages $pg $st] {
        lassign $o id name sym hot bbox
        lassign $hot hx hy
        set d [offpage_dir_of $sym]
        set side [side_of $hot $bbox]
        if {$d eq ""} { lappend lines "  $name  $sym  left alone (direction not known from the symbol name)"; incr skip; continue }
        lassign [::orcadai::style::offpage_shape $d $side] want nrot
        if {$sym eq $want} { incr skip; continue }
        set line "  $name  $sym -> $want ($d, body $side) at ($hx,$hy)"
        # nothing is deleted before the replacement is known to exist
        if {$want eq "OFFPAGE BI-DIRECTIONAL"} {
            if {$bisrc eq ""} { lappend lines "$line  left alone: no OFFPAGE BI-DIRECTIONAL on another page to copy"; incr skip; continue }
        } elseif {![::orcadai::lib_has $::eco::capsym $want]} {
            lappend lines "$line  left alone: '$want' is not in $::eco::capsym"; incr skip; continue
        }
        if {!$apply} { lappend lines $line; incr done; continue }
        if {[catch {
            set page [GetActivePage]
            delete_id $id
            if {$want eq "OFFPAGE BI-DIRECTIONAL"} {
                lassign $bisrc bsch bpage bid
                OPage $bsch $bpage
                UnSelectAll; SelectObjectById $bid; Copy; UnSelectAll
                OPage $sch $here
                set page [GetActivePage]
                # into a free corner first: named there and turned the right way
                set box [::orcadai::page_box $page]
                if {$box eq ""} { error "the page extent cannot be read" }
                lassign $box W H
                set t [offpage_paste $pg $st [expr {$W - 300}] 60]
                [offpage_obj $pg $st [lindex $t 0]] SetName [DboTclHelper_sMakeCString $name]
                for {set i 0} {$i < 2 && [side_of [lindex $t 3] [lindex $t 4]] ne $side} {incr i} {
                    UnSelectAll; SelectObjectById [lindex $t 0]; Rotate; Rotate; UnSelectAll
                    foreach x [offpages $pg $st] { if {[lindex $x 0] == [lindex $t 0]} { set t $x } }
                }
                if {[side_of [lindex $t 3] [lindex $t 4]] ne $side} { delete_id [lindex $t 0]; error "could not turn the copied connector" }
                UnSelectAll; SelectObjectById [lindex $t 0]; Copy; Delete; UnSelectAll
                set n [offpage_paste $pg $st $hx $hy]
            } else {
                set s [::eco::place_sym $page $st offpage $::eco::capsym $want $name $hx $hy $nrot]
                set n [list [lindex $s 2] [lindex $s 1] $want [lindex $s 4] [lindex $s 5]]
            }
            if {[lindex $n 1] ne $name} { error "the new connector is named '[lindex $n 1]'" }
            if {[side_of [lindex $n 3] [lindex $n 4]] ne $side} { error "the new connector faces the wrong way" }
        } e]} {
            lappend lines "$line  FAILED: $e"; incr fail
        } else {
            lappend lines "$line  OK"; incr done
        }
    }
    set r "page.offpage_style [expr {$apply ? {apply} : {report}}] on $here: $done [expr {$apply ? {replaced} : {to replace}}], $skip left as they are, $fail failed"
    if {[llength $lines]} { append r "\n[join [clip $lines] \n]" }
    if {$apply} {
        catch {$pg MarkModified}
        lassign [netdiff $pinsB [::orcadai::all_pins $pg $st]] moved merged
        append r "\n[moved_text $moved]"
        if {$fail} { append r "\na failed connector was deleted and not replaced: put it back with Undo in Capture or eco.offpage" }
    }
    return $r
}

# --------------------------------------------------- power symbols of a page

# power / ground symbols of the page: {object name id {hotspot} rotation cell colour}
proc ::fix::globals {page st} {
    set out {}
    set it [$page NewGlobalsIter $st]
    set g [$it NextGlobal $st]
    while {$g ne "NULL"} {
        set r 0
        catch {set r [$g GetRotation $st]}
        set cell ""
        catch {
            set c [DboTclHelper_sMakeCString]
            [$g GetGlobalSymbol $st] GetName $c
            set cell [DboTclHelper_sGetConstCharPtr $c]
        }
        set col ""
        catch {set col [$g GetColor $st]}
        lappend out [list $g [::orcadai::cstr $g GetName] [$g GetId $st] [::orcadai::pt $g GetOffsetHotSpot $st] $r $cell $col]
        set g [$it NextGlobal $st]
    }
    catch {delete_DboPageGlobalsIter $it}
    return $out
}

# how many supply symbols of the whole design are drawn with each cell:
# dict cell -> count ("(none)" = cell name not readable)
proc ::fix::power_cells {} {
    lassign [::orcadai::pg_scan] design path schs pages
    set st [DboState]
    set d [dict create]
    foreach p $pages {
        catch {
            foreach g [globals [dict get $p pg] $st] {
                lassign $g obj nm id hot r c
                if {[is_gnd $nm]} continue
                dict incr d [dash $c]
            }
        }
    }
    return $d
}

proc ::fix::cell_arg {cell} {
    variable power_cell
    if {$cell eq "" || $cell eq "-"} { set cell $power_cell }
    ::orcadai::check_lib_part $::eco::capsym $cell
    return $cell
}

# Replace one {name id {x y} rotation colour} power symbol by capsym CELL
# called nn. The new symbol has Capture's default text style; its symbol
# colour is set to that of the old one. Errors when nothing could be placed
# (the old symbol is then already deleted).
proc ::fix::swap_capsym {page st t cell nn} {
    lassign $t n id hot r col
    lassign $hot x y
    delete_id $id
    set new [::eco::place_sym $page $st power $::eco::capsym $cell $nn $x $y $r]
    if {$col ne ""} {
        catch {
            set obj [lindex [global_obj $page $st [lindex $new 2]] 0]
            if {[$obj GetColor $st] != $col} { $obj SetColor $col; catch {$obj MarkModified} }
        }
    }
    return $new
}

# Supply symbols of the active page drawn with the cells named in FROM are
# replaced, same name, connection point and rotation: by a copy of a symbol of
# that rail from another page of the design (so it looks like the rest), else
# by capsym CELL (default VCC_CIRCLE). FROM = cell names, or * for every
# supply symbol not drawn with CELL. Without FROM nothing is selected: the command lists the
# cells this page and the whole design are drawn with. A cell name tells which
# library a symbol came from, not what it looks like, so the choice is not
# made here.
proc ::fix::power_style {{mode report} {from ""} {cell ""}} {
    set apply [mode $mode]
    set st [DboState]
    set page [GetActivePage]
    if {$apply} { ::orcadai::guard $page }
    set cell [cell_arg $cell]
    set from [words $from]
    if {$apply && ![llength $from]} { error "name the cells to replace (page.power_style report lists them), or * for every supply symbol not drawn with $cell" }
    set all [expr {[lsearch -exact $from *] >= 0}]
    array set here {}
    set todo {}; set lines {}
    foreach g [globals $page $st] {
        lassign $g obj n id hot r c col
        if {[is_gnd $n]} continue
        set k [dash $c]
        if {![info exists here($k)]} { set here($k) 0 }
        incr here($k)
        if {$c eq $cell} continue
        if {!$all && [lsearch -exact $from $c] < 0} continue
        lappend todo [list $n $id $hot $r $col]
        lappend lines "  $n at ([join $hot ,]) rotation $r: $k -> $cell"
    }
    set dc [power_cells]
    set tot 0
    dict for {k v} $dc { incr tot $v }
    set hl {}
    foreach k [lsort [array names here]] {
        set d 0
        if {[dict exists $dc $k]} { set d [dict get $dc $k] }
        lappend hl "$k x$here($k) (whole design $d of $tot)"
    }
    set r "page.power_style [expr {$apply ? {apply} : {report}}] on [::orcadai::cstr $page GetName]: supply symbols here are drawn with [expr {[llength $hl] ? [join $hl {, }] : {nothing}}]"
    append r "\nA cell name tells which library a symbol came from, not what it looks like: symbols with different cell names can look the same."
    if {![llength $from]} {
        append r "\nNothing selected. Name the cells to replace by $cell: page.power_style report|apply 'CELL CELL' (or * for all that are not $cell)."
        return $r
    }
    append r "\n[llength $todo] symbol(s) [expr {$apply ? {} : {to be }}]replaced by $cell (selected: [join $from { }])"
    if {!$apply || ![llength $todo]} {
        if {[llength $lines]} { append r "\n[join [clip $lines] \n]" }
        return $r
    }
    # A symbol of the same rail drawn the design's way on another page is
    # copied (same drawing, colour and text style); a rail the design does
    # not have elsewhere gets capsym CELL in Capture's default text style.
    set pname [::orcadai::cstr $page GetName]
    if {$all} { set accept [list $cell]; set reject {} } else { set accept {}; set reject $from }
    set pinsB [::orcadai::all_pins $page $st]
    set copied 0; set plain {}; set fail {}
    array set srcof {}
    foreach t $todo {
        lassign $t n id hot rr col
        lassign $hot x y
        if {![info exists srcof($n)]} { set srcof($n) [design_global $n $pname $accept $reject] }
        if {$srcof($n) ne ""} {
            if {[catch {clone_global $page $st $srcof($n) $n $x $y $rr $id} e]} {
                if {[global_obj $page $st $id] ne ""} {
                    lappend fail "$n at ($x,$y): $e (left as it was)"
                } else {
                    lappend fail "$n at ($x,$y): $e"
                }
            } else { incr copied }
        } elseif {[catch {swap_capsym $page $st $t $cell $n} e]} {
            lappend fail "$n at ($x,$y): $e (the old symbol is deleted: Undo in Capture)"
        } else { lappend plain "$n at ($x,$y)" }
    }
    catch {$page MarkModified}
    lassign [netdiff $pinsB [::orcadai::all_pins $page $st]] moved merged
    append r "\n$copied replaced by a copy of the design's own symbol of that rail, [llength $plain] by capsym $cell, [llength $fail] failed; [moved_text $moved]"
    if {[llength $plain]} { append r "\nIn Capture's default text style (the design has no such rail elsewhere to copy): [join [clip $plain] {, }]" }
    if {[llength $fail]} { append r "\nFAILED: [join $fail {; }]" }
    if {[llength $moved]} { append r "\nNo pin should have changed net: check these before saving" }
    return $r
}

# Every power symbol called OLD on the active page becomes NEW at the same
# connection point and rotation. Without CELL each one is replaced by a renamed
# copy of itself (same drawing, colour and text style); with CELL by capsym
# CELL in Capture's default text style. The pins that were on OLD end on NEW:
# that is the purpose, and they are listed.
proc ::fix::rename_rails {old new {mode report} {cell ""}} {
    set apply [mode $mode]
    if {$old eq "" || $new eq "" || $old eq $new} { error "give the old and the new rail name" }
    set st [DboState]
    set page [GetActivePage]
    if {$apply} { ::orcadai::guard $page }
    set keep [expr {$cell eq "" || $cell eq "-"}]
    if {!$keep} { set cell [cell_arg $cell] }
    set todo {}; set lines {}
    foreach g [globals $page $st] {
        lassign $g obj n id hot r c col
        if {$n ne $old} continue
        lappend todo [list $n $id $hot $r $col]
        lappend lines "  ([join $hot ,]) rotation $r, [dash $c]"
    }
    if {![llength $todo]} { error "no power symbol called '$old' on [::orcadai::cstr $page GetName]" }
    set r "eco.rename_rails [expr {$apply ? {apply} : {report}}] '$old' -> '$new' ([expr {$keep ? {same symbol} : "capsym $cell"}]): [llength $todo] symbol(s)\n[join [clip $lines] \n]"
    if {!$apply} { return $r }
    set pinsB [::orcadai::all_pins $page $st]
    set done 0; set fail {}
    foreach t $todo {
        lassign $t n id hot rr col
        lassign $hot x y
        if {$keep} { set rc [catch {clone_global $page $st [list $id] $new $x $y "" $id} e] } else { set rc [catch {swap_capsym $page $st $t $cell $new} e] }
        if {!$rc} { incr done; continue }
        if {[global_obj $page $st $id] ne ""} { lappend fail "($x,$y): $e (left as it was)" } else { lappend fail "($x,$y): $e" }
    }
    catch {$page MarkModified}
    lassign [netdiff $pinsB [::orcadai::all_pins $page $st]] moved merged
    append r "\nreplaced $done, failed [llength $fail]; [moved_text $moved]"
    if {[llength $fail]} { append r "\nFAILED: [join $fail {; }]" }
    return $r
}

# ------------------------------------------------- drawing at coordinates

# 0.7.30: whether the wires lying on the line of (x1,y1)-(x2,y2) cover all of it
proc ::fix::covered {page st x1 y1 x2 y2} {
    set iv {}
    foreach w [::orcadai::page_wires $page $st] {
        lassign $w id a1 b1 a2 b2
        if {$y1 == $y2 && $b1 == $b2 && $b1 == $y1} { lappend iv [list [expr {min($a1,$a2)}] [expr {max($a1,$a2)}]] }
        if {$x1 == $x2 && $a1 == $a2 && $a1 == $x1} { lappend iv [list [expr {min($b1,$b2)}] [expr {max($b1,$b2)}]] }
    }
    if {$y1 == $y2} { set lo [expr {min($x1,$x2)}]; set hi [expr {max($x1,$x2)}] } else { set lo [expr {min($y1,$y2)}]; set hi [expr {max($y1,$y2)}] }
    set reach $lo
    foreach i [lsort -integer -index 0 $iv] {
        lassign $i a b
        if {$a > $reach} break
        if {$b > $reach} { set reach $b }
        if {$reach >= $hi} { return 1 }
    }
    return [expr {$reach >= $hi}]
}

# One straight wire between two points on the 0.1 in grid. Refused when it
# would leave the page or run along an existing wire. When it joins two named
# nets it is taken off again, unless "join" is given.
proc ::fix::wire_draw {x1 y1 x2 y2 {join ""}} {
    lassign [::eco::ctx] st page
    ints $x1 $y1 $x2 $y2
    if {$join ni {"" join}} { error "the last argument can only be join" }
    if {($x1 != $x2 && $y1 != $y2) || ($x1 == $x2 && $y1 == $y2)} { error "a wire is horizontal or vertical and has a length: ($x1,$y1)-($x2,$y2)" }
    foreach v [list $x1 $y1 $x2 $y2] { if {$v % 10} { error "($x1,$y1)-($x2,$y2) is off the 0.1 in grid (multiples of 10)" } }
    ::orcadai::page_check $page $x1 $y1 $x2 $y2 "wire"
    foreach w [::orcadai::page_wires $page $st] {
        lassign $w id a1 b1 a2 b2 wn
        if {$y1 == $y2 && $b1 == $b2 && $b1 == $y1} {
            if {min($x1,$x2) < max($a1,$a2) && max($x1,$x2) > min($a1,$a2)} { error "BLOCKED: the wire would run along wire ($a1,$b1)-($a2,$b2) of net '$wn'" }
        } elseif {$x1 == $x2 && $a1 == $a2 && $a1 == $x1} {
            if {min($y1,$y2) < max($b1,$b2) && max($y1,$y2) > min($b1,$b2)} { error "BLOCKED: the wire would run along wire ($a1,$b1)-($a2,$b2) of net '$wn'" }
        }
    }
    set sb [state $page $st]
    set before [::orcadai::all_ids $page $st]
    UnSelectAll
    PlaceWire [::orcadai::uu $page $x1] [::orcadai::uu $page $y1] [::orcadai::uu $page $x2] [::orcadai::uu $page $y2]
    UnSelectAll
    # Capture may have merged it into a wire it continues: look for a wire
    # that now covers both end points
    # 0.7.30: Capture also cuts the new wire where it passes the end of
    # another wire (a T): the pieces on the same line together must cover it
    set there [::fix::covered $page $st $x1 $y1 $x2 $y2]
    if {!$there} {
        set k [::orcadai::rollback $page $st $before]
        error "VERIFY FAILED: no wire covers ($x1,$y1)-($x2,$y2) after drawing; removed $k new object(s)"
    }
    lassign [changes $sb [state $page $st]] moved merged
    if {[llength $merged] && $join eq ""} {
        set k [::orcadai::rollback $page $st $before]
        error "BLOCKED: the wire joins named nets ([join [lrange $merged 0 9] {, }]); [expr {$k ? "removed $k object(s)" : "it was merged into an existing wire and could not be taken off: Undo in Capture"}]. Give join as the last argument when joining is intended"
    }
    catch {$page MarkModified}
    return "OK wire ($x1,$y1)-($x2,$y2); [moved_text $moved][expr {[llength $merged] ? "\njoined on purpose: [join [lrange $merged 0 9] {, }]" : {}}]"
}

# Write a net name on the horizontal wire through (x,y); the text starts at x.
# A wire that already carries another name is refused (two names on one net
# join two nets): use eco.rename_alias or net_rename.
proc ::fix::alias {x y name} {
    lassign [::eco::ctx] st page
    ints $x $y
    if {$name eq ""} { error "give the net name" }
    lassign [wire_through $page $st $x $y] wid x1 y1 x2 y2 cur
    if {$y1 != $y2} { error "net names go on horizontal wires; the wire through ($x,$y) is vertical" }
    foreach a [aliases_of $page $st $wid] {
        if {[string equal -nocase [lindex $a 1] $name]} { return "OK the wire ($x1,$y1)-($x2,$y2) already carries '$name' (nothing drawn)" }
    }
    if {$cur ne "" && ![::orcadai::is_auto_net $cur] && ![string equal -nocase $cur $name]} {
        error "the wire through ($x,$y) is on the named net '$cur'; writing '$name' there would join two nets"
    }
    set need [::orcadai::alias_len $name]
    ::orcadai::page_check $page $x $y [expr {$x + $need}] $y "net name '$name'"
    set blk [::orcadai::occupied $page $st $x [expr {$y - 14}] [expr {$x + $need - 10}] [expr {$y - 2}]]
    if {$blk ne ""} { error "BLOCKED: no room for '$name' above the wire at ($x,$y): $blk" }
    set sb [state $page $st]
    UnSelectAll
    PlaceNetAlias [::orcadai::uu $page $x] [::orcadai::uu $page $y] $name
    UnSelectAll
    set mine [named_on $page $st $x1 $y1 $x2 $y2 $name]
    if {![llength $mine]} { error "VERIFY FAILED: '$name' is not on the wire ($x1,$y1)-($x2,$y2) after placing it; if a loose name is left at ($x,$y), Undo in Capture" }
    set got [wire_net $page $st $x1 $y1 $x2 $y2]
    if {![string equal -nocase $got $name]} {
        catch { foreach a $mine { delete_id [lindex $a 3] } }
        error "VERIFY FAILED: after writing '$name' the wire is on '$got'; name removed again"
    }
    catch {$page MarkModified}
    lassign [changes $sb [state $page $st]] moved merged
    set r "OK '$name' written at ($x,$y) on the wire ($x1,$y1)-($x2,$y2), was '$cur'; [moved_text $moved]"
    if {[llength $merged]} { append r "\nNamed nets were joined, check that this is what was meant: [join [lrange $merged 0 9] {, }]" }
    return $r
}

# Remove a net name from the wire through (x,y). name is needed only when the
# wire carries several.
proc ::fix::alias_del {x y {name ""}} {
    lassign [::eco::ctx] st page
    ints $x $y
    lassign [wire_through $page $st $x $y] wid x1 y1 x2 y2 cur
    set al [aliases_of $page $st $wid]
    if {$name ne ""} {
        set m {}
        foreach a $al { if {[string equal -nocase [lindex $a 1] $name]} { lappend m $a } }
        set al $m
    }
    if {![llength $al]} { error "the wire ($x1,$y1)-($x2,$y2) carries no net name[expr {$name ne {} ? " '$name'" : {}}]" }
    if {[llength $al] > 1} {
        set l {}
        foreach a $al { lappend l [lindex $a 1] }
        error "the wire carries [llength $al] net names ([join $l {, }]); name the one to remove"
    }
    lassign [lindex $al 0] obj nm loc aid
    set pinsB [::orcadai::all_pins $page $st]
    delete_id $aid
    foreach a [all_aliases $page $st] { if {[lindex $a 3] == $aid} { error "the net name '$nm' is still there" } }
    catch {$page MarkModified}
    lassign [netdiff $pinsB [::orcadai::all_pins $page $st]] moved merged
    return "OK net name '$nm' at ([join $loc ,]) removed from the wire ($x1,$y1)-($x2,$y2); [moved_text $moved]"
}

# Rename the net name OLD written on the wire through (x,y) to NEW: the name is
# deleted and written again at the same place, so Capture works the nets out
# afresh. For one wire of one page; a whole net is renamed with net_rename.
proc ::fix::rename_alias {x y old new} {
    lassign [::eco::ctx] st page
    ints $x $y
    if {$old eq "" || $new eq "" || $old eq $new} { error "give the old and the new net name" }
    lassign [wire_through $page $st $x $y] wid x1 y1 x2 y2 cur
    set m {}
    foreach a [aliases_of $page $st $wid] { if {[lindex $a 1] eq $old} { lappend m $a } }
    if {[llength $m] != 1} { error "the wire ($x1,$y1)-($x2,$y2) carries [llength $m] net name(s) '$old'" }
    lassign [lindex $m 0] obj nm loc aid
    lassign $loc ax ay
    set sb [state $page $st]
    delete_id $aid
    UnSelectAll
    PlaceNetAlias [::orcadai::uu $page $ax] [::orcadai::uu $page $ay] $new
    UnSelectAll
    set mine [named_on $page $st $x1 $y1 $x2 $y2 $new]
    set got [wire_net $page $st $x1 $y1 $x2 $y2]
    if {![llength $mine] || ![string equal -nocase $got $new]} {
        # put the old name back
        set back "the old name could not be put back (Undo in Capture)"
        catch {
            foreach a $mine { delete_id [lindex $a 3] }
            UnSelectAll
            PlaceNetAlias [::orcadai::uu $page $ax] [::orcadai::uu $page $ay] $old
            UnSelectAll
            if {[string equal -nocase [wire_net $page $st $x1 $y1 $x2 $y2] $old]} { set back "'$old' written again" }
        }
        error "VERIFY FAILED: after writing '$new' the wire ($x1,$y1)-($x2,$y2) [expr {[llength $mine] ? "is on '$got'" : "does not carry it"}]; $back"
    }
    catch {$page MarkModified}
    lassign [changes $sb [state $page $st]] moved merged
    set r "OK '$old' -> '$new' at ($ax,$ay) on the wire ($x1,$y1)-($x2,$y2); [moved_text $moved]"
    # the wire itself going from OLD to NEW is the rename, not a join
    set other {}
    foreach m $merged { if {![string match "wire ($x1,$y1)-($x2,$y2) *" $m] && ![string match "wire ($x2,$y2)-($x1,$y1) *" $m]} { lappend other $m } }
    if {[llength $other]} { append r "\nOther named nets changed with it, check that this is what was meant: [join [lrange $other 0 9] {, }]" }
    return $r
}

# A ground symbol pointing down with its connection point on (x,y): a copy of
# the page's own downward ground symbol of that name, else capsym GND.
proc ::fix::gnd {x y {name GND} {join ""}} {
    lassign [::eco::ctx] st page
    ints $x $y
    if {$name eq "join"} { set join join; set name GND }
    if {$join ni {"" join}} { error "the last argument can only be join" }
    ::orcadai::page_check $page [expr {$x - 20}] $y [expr {$x + 20}] [expr {$y + 30}] "ground symbol"
    foreach s [::orcadai::symbols $page $st] {
        if {[lindex $s 0] eq "global" && [lindex $s 4] eq [list $x $y]} { error "a power or ground symbol ('[lindex $s 1]') already has its connection point at ($x,$y)" }
    }
    set blk [::orcadai::occupied $page $st [expr {$x - 12}] [expr {$y + 2}] [expr {$x + 12}] [expr {$y + 16}]]
    if {$blk ne ""} { error "BLOCKED: no room for a ground symbol below ($x,$y): $blk" }
    # the page's own downward symbol of that name, the most common shape first
    array set shape {}
    foreach s [::orcadai::symbols $page $st] {
        lassign $s kind nm id loc hot bb
        if {$kind ne "global" || $nm ne $name} continue
        lassign $bb bx0 by0 bx1 by1
        if {[points $hot $bb] eq "down"} { lappend shape([expr {$bx1 - $bx0}]x[expr {$by1 - $by0}]) $id }
    }
    set src ""; set most 0
    foreach k [array names shape] { if {[llength $shape($k)] > $most} { set most [llength $shape($k)]; set src [lindex $shape($k) 0] } }
    set sb [state $page $st]
    set before [::orcadai::all_ids $page $st]
    if {$src ne ""} {
        set new [paste_symbol $page $st $src $x $y]
        set how "copied from this page"
    } else {
        set cell GND
        if {[info commands ::mate::ground_cell] ne ""} { set cell [::mate::ground_cell $name] }
        set new [::eco::place_sym $page $st power $::eco::capsym $cell $name $x $y 0]
        if {[points [lindex $new 4] [lindex $new 5]] ne "down"} {
            delete_id [lindex $new 2]
            error "capsym $cell does not point down as placed, and this page has no downward '$name' to copy; removed"
        }
        set how "capsym $cell"
    }
    lassign [changes $sb [state $page $st]] moved merged
    if {[llength $merged] && $join eq ""} {
        set k [::orcadai::rollback $page $st $before]
        error "BLOCKED: '$name' at ($x,$y) would join named nets ([join [lrange $merged 0 9] {, }]); removed $k object(s). Give join as the last argument when that is intended"
    }
    catch {$page MarkModified}
    return "OK '$name' pointing down at ($x,$y) ($how); [moved_text $moved][expr {[llength $merged] ? "\njoined on purpose: [join [lrange $merged 0 9] {, }]" : {}}]"
}

# A power symbol pointing up with its connection point on (x,y): a copy of the
# page's own upward symbol of that rail, else a copy of that rail's symbol
# from another page (both: same drawing, colour and text style), else capsym
# VCC_CIRCLE in Capture's default text style. Giving CELL forces capsym CELL.
proc ::fix::power {x y name {cell ""} {join ""}} {
    lassign [::eco::ctx] st page
    ints $x $y
    if {$cell eq "join"} { set join join; set cell "" }
    if {$join ni {"" join}} { error "the last argument can only be join" }
    if {$name eq "" || [is_gnd $name]} { error "eco.power is for supply rails; use eco.gnd for ground" }
    ::orcadai::page_check $page [expr {$x - 20}] [expr {$y - 30}] [expr {$x + 20}] $y "power symbol '$name'"
    foreach s [::orcadai::symbols $page $st] {
        if {[lindex $s 0] eq "global" && [lindex $s 4] eq [list $x $y]} { error "a power or ground symbol ('[lindex $s 1]') already has its connection point at ($x,$y)" }
    }
    set blk [::orcadai::occupied $page $st [expr {$x - 12}] [expr {$y - 16}] [expr {$x + 12}] [expr {$y - 2}]]
    if {$blk ne ""} { error "BLOCKED: no room for a power symbol above ($x,$y): $blk" }
    set lib $::eco::capsym
    set src ""
    set forced [expr {$cell ne "" && $cell ne "-"}]
    if {!$forced} {
        # the page's own upward symbol of that rail looks exactly like the rest
        foreach s [::orcadai::symbols $page $st] {
            lassign $s kind nm id loc hot bb
            if {$src eq "" && $kind eq "global" && $nm eq $name && [points $hot $bb] eq "up"} { set src $id }
        }
        set cell $::fix::power_cell
    }
    set far ""
    if {$src eq "" && !$forced} { set far [design_global $name [::orcadai::cstr $page GetName] {} {}] }
    set sb [state $page $st]
    set before [::orcadai::all_ids $page $st]
    if {$src ne ""} {
        set new [paste_symbol $page $st $src $x $y]
        set how "copied from this page"
    } elseif {$far ne "" && ![catch {clone_global $page $st $far $name $x $y 0} new]} {
        set how "copied from [lindex $far 2]"
    } else {
        set new [::eco::place_sym $page $st power $lib $cell $name $x $y 0]
        set how "capsym $cell, Capture's default text style"
    }
    if {[points [lindex $new 4] [lindex $new 5]] ne "up"} {
        delete_id [lindex $new 2]
        error "'$how' does not point up as placed (its connection point is not in the lower half of the symbol); removed"
    }
    lassign [changes $sb [state $page $st]] moved merged
    if {[llength $merged] && $join eq ""} {
        set k [::orcadai::rollback $page $st $before]
        error "BLOCKED: '$name' at ($x,$y) would join named nets ([join [lrange $merged 0 9] {, }]); removed $k object(s). Give join as the last argument when that is intended"
    }
    catch {$page MarkModified}
    return "OK '$name' ($how) pointing up at ($x,$y); [moved_text $moved][expr {[llength $merged] ? "\njoined on purpose: [join [lrange $merged 0 9] {, }]" : {}}]"
}

# Delete the power or ground symbol whose connection point is (x,y).
proc ::fix::sym_delete {x y} {
    lassign [::eco::ctx] st page
    ints $x $y
    set hits {}
    foreach s [::orcadai::symbols $page $st] {
        if {[lindex $s 0] eq "global" && [lindex $s 4] eq [list $x $y]} { lappend hits $s }
    }
    if {![llength $hits]} { error "no power or ground symbol with its connection point at ($x,$y)" }
    if {[llength $hits] > 1} { error "[llength $hits] power or ground symbols share the connection point ($x,$y)" }
    lassign [lindex $hits 0] kind nm id
    set pinsB [::orcadai::all_pins $page $st]
    delete_id $id
    foreach s [::orcadai::symbols $page $st] { if {[lindex $s 2] == $id} { error "the symbol '$nm' at ($x,$y) is still there" } }
    catch {$page MarkModified}
    lassign [netdiff $pinsB [::orcadai::all_pins $page $st]] moved merged
    return "OK '$nm' at ($x,$y) deleted; [moved_text $moved]"
}

# ------------------------------------------------------- run_engine commands

namespace eval ::orcadai::run {
    variable cmds
    # kind "design": works on the whole design, no schematic page need be open
    dict set cmds fix.voltage        {::fix::voltage       0 9 design}
    dict set cmds fix.nl_color       {::fix::nl_color      0 3 design}
    dict set cmds part.color         {::fix::part_color    2 3 design}
    dict set cmds part.props         {::fix::part_props    1 1 design}
    dict set cmds part.set_prop      {::fix::part_set_prop 3 3 design}
    dict set cmds eco.nc_flag        {::fix::nc_flag       2 2 edit}
    dict set cmds page.offpage_style {::fix::offpage_style 0 1 edit}
    dict set cmds page.power_style   {::fix::power_style   0 3 edit}
    dict set cmds eco.rename_rails   {::fix::rename_rails  2 4 edit}
    dict set cmds wire.draw          {::fix::wire_draw     4 5 edit}
    dict set cmds eco.alias          {::fix::alias         3 3 edit}
    dict set cmds eco.alias_del      {::fix::alias_del     2 3 edit}
    dict set cmds eco.rename_alias   {::fix::rename_alias  4 4 edit}
    dict set cmds eco.gnd            {::fix::gnd           2 4 edit}
    dict set cmds eco.power          {::fix::power         3 5 edit}
    dict set cmds sym.delete         {::fix::sym_delete    2 2 edit}
}
