# BlockFill.tcl -- CaptureMate: fill a row of IC pins the way engineers draw
# them (engine 0.7.8).
#
# For pins on the left or right edge of an IC, each row is drawn on the pin's
# own line, outward from the IC:
#   pin -- [series part] -- off-page        (off-page column aligned for all rows)
# and pull-ups / pull-downs go to the page's pull-up column for their rail (or
# a horizontal pull-up next to the row when there is no column). Rules: 13
# production designs (style_rules): off-page on the pin's side 94-100%, series
# part horizontal between pin and off-page 90%, on the pin's row 81%.
#
# rows: list of dicts with keys
#   pin          pin number (required)
#   offpage      net name for an off-page connector at the end of the row
#   dir          in | out | bi | auto (default auto)
#   series       part number of a series part on the row
#   pull         part number of a pull-up / pull-down on the row's net
#   rail         power or ground net of that pull-up / pull-down
# Everything is one transaction: on any failure all of it is removed again.

namespace eval ::orcadai::block {}

proc ::orcadai::block::db_shape {pn} {
    set row [::orcadai::db_part $pn]
    lassign [::orcadai::db_symbol $row] lib sym
    return [list $lib $sym [dict get $row Value] [::orcadai::db_props_of $row]]
}

# horizontal geometry of a 2-pin part, measured once per session
proc ::orcadai::block::hgeom {page st lib sym tx ty} {
    set key "$lib|$sym|h"
    if {![info exists ::orcadai::geom($key)] || [llength $::orcadai::geom($key)] < 4} {
        set obs [::orcadai::obstacles $page $st]
        lassign [::orcadai::page_size $page] W H
        lassign [::orcadai::find_spot $obs [list [list -60 -60 60 60]] $tx $ty 0 0 800 $W $H] px py
        set ::orcadai::geom($key) [::orcadai::probe_geom $page $st $lib $sym $px $py h]
    }
    return $::orcadai::geom($key)
}

proc ::orcadai::block::fill {ic rows} {
    set st [DboState]
    set page [GetActivePage]
    ::orcadai::guard $page
    ::orcadai::style::learn $page
    set inst [::orcadai::find_part $page $ic $st]
    # IC outline from its pins
    set pins {}
    set pit [$inst NewPinsIter $st]
    set p [$pit NextPin $st]
    while {$p != "NULL"} {
        lappend pins [concat [list [::orcadai::cstr $p GetPinNumber]] [::orcadai::pt $p GetOffsetHotSpot $st]]
        set p [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    set xs {}; foreach q $pins { lappend xs [lindex $q 1] }
    set x1 [::tcl::mathfunc::min {*}$xs]; set x2 [::tcl::mathfunc::max {*}$xs]
    set offlen [::orcadai::style::get offpage_len]
    set gap 60    ;# pin to series part
    set after 40  ;# series part to the off-page column, beyond the part's far pin

    # ---- plan every row: geometry and free space, before drawing anything
    set plan {}
    set skipped {}
    set farmost 0
    foreach r $rows {
        set pn [dict get $r pin]
        set q [lsearch -inline -index 0 $pins $pn]
        if {$q eq ""} { lappend skipped "$pn: no such pin on $ic"; continue }
        lassign $q - hx hy
        if {$hx == $x1} { set out -1 } elseif {$hx == $x2} { set out 1 } else { lappend skipped "$pn: not on the left or right edge of $ic"; continue }
        lassign [::orcadai::find_pin $page $ic $pn $st] - pp
        if {[llength [::eco::wires_at $page $st $hx $hy]]} { lappend skipped "$pn: already has a wire"; continue }
        set reach $offlen
        set ser {}
        if {[dict exists $r series] && [dict get $r series] ne ""} {
            lassign [db_shape [dict get $r series]] lib sym val props
            lassign [hgeom $page $st $lib $sym $hx $hy] nrot rb rp rf
            set near ""; set far ""
            foreach x $rp { if {[lindex $x 3] == -$out} { set near $x } elseif {[lindex $x 3] == $out} { set far $x } }
            if {$near eq "" || $far eq ""} { lappend skipped "$pn: cannot lay [dict get $r series] horizontally"; continue }
            set span [expr {abs([lindex $far 1] - [lindex $near 1])}]
            set ser [list $lib $sym $val $props $nrot $near $far $span]
        }
        dict set r _hx $hx; dict set r _hy $hy; dict set r _out $out; dict set r _ser $ser; dict set r _gap $gap
        lappend plan $r
    }
    # series parts on neighbouring rows (closer than 0.3 in) are staggered into a
    # second lane, the way people draw AC caps on a differential pair, so their
    # reference and value texts do not sit on top of each other
    set lanes {}
    foreach side {-1 1} {
        set rs {}
        foreach r $plan { if {[dict get $r _out] == $side && [llength [dict get $r _ser]]} { lappend rs [list [dict get $r _hy] [dict get $r pin]] } }
        set prevy ""; set prevlane 1
        foreach q [lsort -integer -index 0 $rs] {
            lassign $q y pn
            set lane [expr {($prevy ne "" && $y - $prevy < 30 && $prevlane == 0) ? 1 : 0}]
            dict set lanes $pn $lane
            set prevy $y; set prevlane $lane
        }
    }
    set np {}
    foreach r $plan {
        set reach $offlen
        set ser [dict get $r _ser]
        if {[llength $ser]} {
            set span [lindex $ser 7]
            set lane [dict get $lanes [dict get $r pin]]
            set g [expr {$gap + $lane * ($span + 40)}]
            dict set r _gap $g
            set reach [expr {max($offlen, $g + $span + $after)}]
        }
        set farmost [expr {max($farmost, $reach)}]
        lappend np $r
    }
    set plan $np
    # one off-page column for the whole side: the farthest row sets it
    set ok {}
    foreach r $plan {
        set hx [dict get $r _hx]; set hy [dict get $r _hy]; set out [dict get $r _out]
        set ox [expr {$hx + $out * $farmost}]
        set name [expr {[dict exists $r offpage] ? [dict get $r offpage] : ""}]
        set tw [expr {$name eq "" ? 0 : 7 * [string length $name] + 40}]
        set ex [expr {$ox + $out * $tw}]
        set blk [::orcadai::occupied $page $st [expr {min($hx,$ex) + ($out > 0 ? 1 : 0)}] [expr {$hy - 4}] [expr {max($hx,$ex) - ($out < 0 ? 1 : 0)}] [expr {$hy + 4}]]
        if {$blk ne ""} { lappend skipped "[dict get $r pin]: row blocked by $blk"; continue }
        dict set r _ox $ox
        lappend ok $r
    }
    if {![llength $ok]} { error "nothing drawn: [join $skipped {; }]" }

    # ---- draw
    set before [::orcadai::all_ids $page $st]
    set done {}
    set lines {}
    if {[catch {
        foreach r $ok {
            set pn [dict get $r pin]
            set hx [dict get $r _hx]; set hy [dict get $r _hy]; set out [dict get $r _out]; set ox [dict get $r _ox]
            set name [expr {[dict exists $r offpage] ? [dict get $r offpage] : ""}]
            set line "$ic.$pn"
            set endx $ox
            set ser [dict get $r _ser]
            if {[llength $ser]} {
                lassign $ser lib sym val props nrot near far span
                set nx [expr {$hx + $out * [dict get $r _gap]}]
                set gx [expr {$nx - [lindex $near 1]}]
                set gy [expr {$hy - [lindex $near 2]}]
                set id [::orcadai::place_part $page $st $lib $sym $gx $gy $nrot]
                set pi [::orcadai::inst_by_id $page $st $id]
                set oldref [::orcadai::cstr $pi GetReference]
                if {[regexp {^([A-Za-z_]+)\?$} $oldref -> pfx]} { ::orcadai::set_prop $pi "Part Reference" [::orcadai::next_reference $page $pfx] }
                if {$val ne ""} { ::orcadai::set_prop [::orcadai::inst_by_id $page $st $id] Value $val }
                foreach {k v} $props { ::orcadai::set_prop [::orcadai::inst_by_id $page $st $id] $k $v }
                ::orcadai::set_prop [::orcadai::inst_by_id $page $st $id] ORCADAI_PLACED 1
                catch {::orcadai::style::apply_texts $page [::orcadai::inst_by_id $page $st $id]}
                set m [::orcadai::measure_inst [::orcadai::inst_by_id $page $st $id] $st]
                set rref "[::orcadai::cstr [::orcadai::inst_by_id $page $st $id] GetReference]"
                lassign [lindex $m 0] lx ly
                set fx ""
                foreach x [lindex $m 2] {
                    lassign $x num px py
                    if {$py != $hy} { error "$rref landed off the row of $ic.$pn" }
                    if {$px == $nx} { set nnum $num } else { set fx $px; set fnum $num }
                }
                if {$fx eq ""} { error "$rref landed elsewhere" }
                UnSelectAll
                PlaceWire [::orcadai::uu $page $hx] [::orcadai::uu $page $hy] [::orcadai::uu $page $nx] [::orcadai::uu $page $hy]
                UnSelectAll
                append line " - $rref"
                set srcx $fx
                dict set r _rref "$rref@$lx,$ly"; dict set r _fnum $fnum
            } else {
                set srcx $hx
            }
            if {$name ne ""} {
                UnSelectAll
                PlaceWire [::orcadai::uu $page $srcx] [::orcadai::uu $page $hy] [::orcadai::uu $page $ox] [::orcadai::uu $page $hy]
                UnSelectAll
                set d [::orcadai::style::offpage_dir $page $name [expr {[dict exists $r dir] ? [dict get $r dir] : "auto"}]]
                lassign [::orcadai::style::offpage_shape $d [expr {$out > 0 ? "right" : "left"}]] osym onrot
                ::eco::place_sym $page $st offpage $::eco::capsym $osym $name $ox $hy $onrot
                append line " - off-page $name ($osym, $d)"
                # the net the row ends on
                if {[llength $ser]} {
                    ::orcadai::verify_pin_net $page $st [dict get $r _rref] [dict get $r _fnum] $name
                } else {
                    ::orcadai::verify_pin_net $page $st $ic $pn $name
                }
            }
            lappend done $r
            lappend lines $line
        }
    } e]} {
        set n [::orcadai::rollback $page $st $before]
        error "NOT DONE, removed $n object(s): $e"
    }
    catch {$page MarkModified}

    # ---- pull-ups / pull-downs: the page's column for the rail, else next to the row
    foreach r $done {
        if {![dict exists $r pull] || [dict get $r pull] eq ""} continue
        set rail [dict get $r rail]
        set kind [expr {[::orcadai::style::is_gnd $rail] ? "pulldown" : "pullup"}]
        # on the row's named net: the series part's far pin, else the IC pin
        if {[dict exists $r _rref]} { set tref [dict get $r _rref]; set tpin [dict get $r _fnum] } else { set tref $ic; set tpin [dict get $r pin] }
        if {[catch {set res [::orcadai::db_add $kind $tref $tpin [dict get $r pull] $rail]} e]} {
            lappend lines "$ic.[dict get $r pin] $kind NOT DONE: $e"
        } else {
            lappend lines "$ic.[dict get $r pin] $kind: [string range $res 0 160]"
        }
    }
    set out "OK $ic: [llength $done] row(s) drawn, off-page column at x=[dict get [lindex $done 0] _ox]\n  [join $lines "\n  "]"
    if {[llength $skipped]} { append out "\nskipped: [join $skipped {; }]" }
    return $out
}

proc ::orcadai::srv::t_fill_pins {pg ic rows} {
    page $pg
    return [::orcadai::block::fill $ic $rows]
}
namespace eval ::orcadai::srv { dict set tools fill_pins {3 3} }
