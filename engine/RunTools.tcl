# RunTools.tcl -- CaptureMate: run the engine's own helper commands from Claude
# (engine 0.7.17). Only the commands listed here can be run; there is no way to
# pass arbitrary Tcl. Commands that change the design check the write guard
# themselves (::orcadai::guard), exactly as when typed in the Command Window.
#
# Server tool: run <page> <command> ?arg ...?   (page "" = the active page)

namespace eval ::orcadai::run {
    # command -> {proc min max kind}; kind: edit | read | design (whole design)
    variable cmds {
        eco.nc              {::eco::nc               3 3 edit}
        eco.offpage         {::eco::offpage          3 5 edit}
        eco.rename_rail     {::eco::rename_rail      3 3 edit}
        eco.replace         {::eco::replace          2 2 edit}
        eco.place_db        {::eco::place_db         3 7 edit}
        eco.strip_tp        {::eco::strip_tp         1 2 edit}
        eco.swap2           {::eco::swap2            2 3 edit}
        eco.rename_offpage  {::eco::rename_offpage   3 3 edit}
        eco.strip_offpage   {::eco::strip_offpage    2 2 edit}
        eco.branch_offpage  {::eco::branch_offpage   5 5 edit}
        eco.join_wire       {::orcadai::join_pin_to_wire 2 3 edit}
        eco.label           {::orcadai::label_pin_net 3 3 edit}
        wire.delete         {::orcadai::wire_delete  2 2 edit}
        page.size           {::orcadai::run::page_size 0 0 read}
        lib.check           {::orcadai::run::lib_check 1 1 read}
        style.describe      {::orcadai::run::style_describe 0 0 read}
        style.forget        {::orcadai::style::forget 0 0 read}
        style.pull_columns  {::orcadai::run::pull_columns 1 1 read}
        style.offpage_dir   {::orcadai::run::offpage_dir 1 2 read}
        page.notes          {::orcadai::run::notes   0 0 read}
        pin.info            {::orcadai::run::pin_info 2 2 read}
    }
}

proc ::orcadai::run::style_describe {} {
    ::orcadai::style::learn ""
    return [::orcadai::style::describe]
}
proc ::orcadai::run::pull_columns {rail} {
    set out {}
    foreach c [::orcadai::style::pull_columns [GetActivePage] $rail] {
        lassign $c rx busx pitch lasty side n refs
        lappend out "rail pins x=$rx, bus x=$busx, pitch $pitch, lowest rail pin y=$lasty, rail on the [expr {$side < 0 ? {left} : {right}}], $n parts: [join $refs ,]"
    }
    return [expr {[llength $out] ? [join $out \n] : "no column for $rail on this page"}]
}
proc ::orcadai::run::offpage_dir {net {dir auto}} {
    set page [GetActivePage]
    set d [::orcadai::style::offpage_dir $page $net $dir]
    set l [::orcadai::style::offpage_shape $d right]
    set r [::orcadai::style::offpage_shape $d left]
    return "$net on this page: $d -> [lindex $l 0] (turned [lindex $l 1] at a right end, [lindex $r 1] at a left end)"
}
proc ::orcadai::run::notes {} {
    set out {}
    foreach t [::orcadai::comment_texts [GetActivePage] [DboState]] {
        lassign $t x1 y1 x2 y2 txt
        lappend out "($x1,$y1)-($x2,$y2) $txt"
    }
    return [expr {[llength $out] ? [join $out \n] : "no notes on this page"}]
}
proc ::orcadai::run::pin_info {ref pin} {
    set st [DboState]
    set page [GetActivePage]
    lassign [::orcadai::find_pin $page $ref $pin $st] inst p
    lassign [::orcadai::pin_geom $p $st] hx hy dx dy
    set dirn [expr {$dx < 0 ? "left" : $dx > 0 ? "right" : $dy < 0 ? "up" : "down"}]
    set net [::orcadai::netname $p $st]
    return "$ref.$pin at ($hx,$hy) points $dirn, net '[expr {$net eq {} ? {-} : $net}]', [llength [::eco::wires_at $page $st $hx $hy]] wire(s) on it"
}

proc ::orcadai::srv::t_run {pg cmd args} {
    if {![dict exists $::orcadai::run::cmds $cmd]} {
        error "unknown command '$cmd'; allowed: [join [lsort [dict keys $::orcadai::run::cmds]] {, }]"
    }
    lassign [dict get $::orcadai::run::cmds $cmd] procname mn mx kind
    if {[llength $args] < $mn || [llength $args] > $mx} { error "$cmd takes $mn to $mx arguments, got [llength $args]" }
    if {[string match ::eco::* $procname] && [info commands $procname] eq ""} {
        source -encoding utf-8 [file join $::orcadai::srv::dir EcoTools.tcl]
    }
    # kind "design": a command on the whole design needs no active schematic page
    if {$kind ne "design" || $pg ne ""} { page $pg }
    return [$procname {*}$args]
}
namespace eval ::orcadai::srv { dict set tools run {2 12} }

# page size and the area parts may be placed in
proc ::orcadai::run::page_size {} {
    set page [GetActivePage]
    set g [$page GetPhysicalGranularity]
    set b [::orcadai::page_box $page]
    set nm ""
    catch {set nm [::orcadai::cstr $page GetSizeName]}
    if {$b eq ""} { return "page size '$nm': extent cannot be read (metric page?)" }
    lassign $b w h
    return "page size '$nm': 0..$w x 0..$h database units = [format %.2f [expr {$w / double($g)}]] x [format %.2f [expr {$h / double($g)}]] in"
}

# where a part number's symbol comes from and whether Capture can place it
proc ::orcadai::run::lib_check {pn} {
    set row [::orcadai::db_part $pn]
    lassign [::eco::pick_lib $row] lib sym
    set ex [file exists $lib]
    set used ""
    catch {set used [::eco::lib_in_design $sym]}
    set verdict OK
    if {[catch {::orcadai::check_lib_part $lib $sym} e]} { set verdict $e }
    set pk {}; set sy {}
    if {$ex} { lassign [::orcadai::lib_names $lib] pk sy }
    return "$pn -> symbol '$sym' in $lib\nlibrary file reachable: [expr {$ex ? {yes} : {NO}}]; read through the API: [expr {[llength $pk] + [llength $sy] ? "[llength $pk] packages, [llength $sy] symbols" : "no"}]\nsymbol already used in this design: [expr {$used ne {} ? "yes ($used)" : {no}}]\nplace_db: $verdict"
}
