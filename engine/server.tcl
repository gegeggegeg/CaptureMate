# server.tcl  -- OrCAD Capture 22.1
# Lets the OrCAD MCP server (and so Claude) drive the layout engine.
# Listens on 127.0.0.1 only. Each request is one line:
#     <tool> <base64 utf-8 arg> <base64 utf-8 arg> ...
# and gets one line back:
#     OK <text>      or      ERR <text>
# with backslash and newline escaped as \\ and \n.
# Only the tools listed in ::orcadai::srv::tools can be called; arguments are
# never evaluated as code. Edits are allowed only on designs matching the
# pattern given to ::orcadai::serve; saving is never done from here.
#
# Start (Capture Command Window):
#     source {<engine folder>/server.tcl}
#     ::orcadai::serve {D:?CLAUDE?*.DSN}
# Stop:
#     ::orcadai::stop

source [file join [file dirname [info script]] db.tcl]
source [file join [file dirname [info script]] route.tcl]
source [file join [file dirname [info script]] design.tcl]
source [file join [file dirname [info script]] batch.tcl]
source [file join [file dirname [info script]] decap_row.tcl]
source [file join [file dirname [info script]] pages.tcl]

namespace eval ::orcadai::srv {
    # kept when this file is loaded again, so a running listener is not lost
    variable listen
    variable log
    if {![info exists listen]} { set listen ""; set log "" }
    variable port 47100
    variable dir [file dirname [info script]]
    # tool -> number of arguments (min max)
    variable tools {
        ping          {0 0}
        status        {0 0}
        list_pages    {0 0}
        open_page     {1 1}
        read_page     {0 1}
        dump_design   {0 0}
        batch_begin   {0 0}
        batch_mark    {0 1}
        batch_rollback {0 0}
        batch_end     {0 0}
        db_query      {1 20}
        db_part       {1 1}
        refresh_db    {0 0}
        add_pullup    {4 6}
        add_pulldown  {4 6}
        add_decap     {4 6}
        add_series    {4 6}
        add_decap_row {5 30}
        remove_part   {1 3}
        new_design    {1 1}
        save_design   {0 1}
        place_part    {4 8}
        connect_pin   {4 5}
        route_wire    {4 5}
        route_net     {1 3}
        pages_report  {0 0}
        insert_page   {2 2}
        renumber_pages {0 0}
    }
}

proc ::orcadai::serve {allow {port 47100}} {
    variable ::orcadai::srv::listen
    variable ::orcadai::srv::dir
    if {$allow eq ""} { error "give the design path pattern that may be edited, e.g. {D:?CLAUDE?*.DSN}" }
    stop
    allow_writes $allow
    set ::orcadai::srv::port $port
    set ::orcadai::srv::listen [socket -server ::orcadai::srv::accept -myaddr 127.0.0.1 $port]
    set ::orcadai::srv::log [open [file join $dir server_log.txt] a]
    fconfigure $::orcadai::srv::log -encoding utf-8 -buffering line
    ::orcadai::srv::L "listening on 127.0.0.1:$port, edits allowed on $allow"
    return "OrCAD engine listening on 127.0.0.1:$port; edits allowed only on designs matching $allow"
}

proc ::orcadai::stop {} {
    if {$::orcadai::srv::listen ne ""} {
        catch {close $::orcadai::srv::listen}
        set ::orcadai::srv::listen ""
    }
    if {$::orcadai::srv::log ne ""} { catch {close $::orcadai::srv::log}; set ::orcadai::srv::log "" }
    return stopped
}

proc ::orcadai::srv::L {m} {
    variable log
    if {$log ne ""} { catch {puts $log "[clock format [clock seconds] -format {%Y-%m-%d %H:%M:%S}] $m"} }
}

proc ::orcadai::srv::accept {ch addr p} {
    fconfigure $ch -translation lf -encoding utf-8 -blocking 0 -buffering line
    fileevent $ch readable [list ::orcadai::srv::request $ch]
}

proc ::orcadai::srv::esc {s} { return [string map [list \\ \\\\ \n \\n \r {}] $s] }

proc ::orcadai::srv::request {ch} {
    if {[catch {gets $ch line} n] || $n < 0} {
        if {[catch {eof $ch} e] || $e} { catch {close $ch} }
        return
    }
    set t0 [clock milliseconds]
    set words [split [string trim $line] " "]
    set tool [lindex $words 0]
    set args {}
    set bad 0
    foreach w [lrange $words 1 end] {
        if {[catch {lappend args [encoding convertfrom utf-8 [binary decode base64 $w]]}]} { set bad 1 }
    }
    if {$bad} {
        set ok 1; set res "malformed argument encoding"
    } else {
        set ok [catch {dispatch $tool $args} res]
    }
    L "[expr {$ok ? {ERR} : {OK }}] $tool [list $args] ([expr {[clock milliseconds] - $t0}] ms) [string range $res 0 300]"
    catch {
        puts $ch "[expr {$ok ? {ERR} : {OK}}] [esc $res]"
        flush $ch
    }
    catch {close $ch}
}

proc ::orcadai::srv::dispatch {tool argv} {
    variable tools
    if {![dict exists $tools $tool]} { error "unknown tool '$tool'" }
    lassign [dict get $tools $tool] mn mx
    if {[llength $argv] < $mn || [llength $argv] > $mx} { error "$tool takes $mn to $mx arguments, got [llength $argv]" }
    return [t_$tool {*}$argv]
}

# ------------------------------------------------------------------ helpers

proc ::orcadai::srv::jdict {d} {
    set parts {}
    dict for {k v} $d { lappend parts "[::orcadai::jstr $k]:[::orcadai::jstr $v]" }
    return "{[join $parts ,]}"
}

# Schematic folder containing a page of the active design.
proc ::orcadai::srv::schematic_of {pagename} {
    set st [DboState]
    set design [GetActivePMDesign]
    set found ""
    set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            if {[::orcadai::cstr $pg GetName] eq $pagename} { set found [::orcadai::cstr $sch GetName] }
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    if {$found eq ""} { error "page '$pagename' not found in the active design" }
    return $found
}

# Make sure a schematic page is the active view: the named page if given,
# otherwise whatever page is active now.
proc ::orcadai::srv::page {{name ""}} {
    if {$name ne ""} {
        set cur ""
        catch {set cur [::orcadai::cstr [GetActivePage] GetName]}
        if {$cur ne $name} { OPage [schematic_of $name] $name }
    }
    if {[catch {set p [GetActivePage]}] || $p eq "NULL" || $p eq ""} {
        error "no schematic page is active in Capture; click on a schematic page (or give the page name)"
    }
    return $p
}

# ------------------------------------------------------------------- tools

proc ::orcadai::srv::t_ping {} { return pong }

proc ::orcadai::srv::t_status {} {
    set d [dict create port $::orcadai::srv::port write_allow $::orcadai::write_allow]
    if {![catch {set p [GetActivePage]}] && $p ne "NULL" && $p ne ""} {
        dict set d design [::orcadai::design_path $p]
        dict set d page [::orcadai::cstr $p GetName]
        dict set d writable [expr {![catch {::orcadai::guard $p}]}]
    } else {
        dict set d page ""
    }
    dict set d cis_explorer_open [expr {![catch {IsCisExplorerOpen} o] && $o == 1}]
    if {[catch {::orcadai::db_info} di]} { set di "error: $di" }
    dict set d parts_cache $di
    return [jdict $d]
}

proc ::orcadai::srv::t_list_pages {} {
    set st [DboState]
    set design [GetActivePMDesign]
    set out {}
    set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            lappend out [::orcadai::jstr [::orcadai::cstr $pg GetName]]
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    return "\[[join $out ,]\]"
}

proc ::orcadai::srv::t_open_page {name} {
    page $name
    return "active page: $name"
}

proc ::orcadai::srv::t_read_page {{name ""}} {
    variable dir
    page $name
    set f [file join $dir mcp_page.json]
    ::orcadai::dump_page $f
    set h [open $f r]
    fconfigure $h -encoding utf-8
    set s [read $h]
    close $h
    return $s
}

# Whole-design connectivity, read straight from the database (no page is
# opened). Writes mcp_design.json next to this file and returns a short JSON
# with its path; the MCP server reads the file itself.
proc ::orcadai::srv::t_dump_design {} {
    variable dir
    return [::orcadai::dump_design [file join $dir mcp_design.json]]
}

# Page numbering (pages.tcl)
proc ::orcadai::srv::t_pages_report {} { return [::orcadai::pages_report] }
proc ::orcadai::srv::t_insert_page {number name} { return [::orcadai::insert_page $number $name] }
proc ::orcadai::srv::t_renumber_pages {} { return [::orcadai::renumber_pages] }

# Row of capacitors on shared power and ground rails (decap_row.tcl):
# ref pin ground page pn1 pn2 ...
proc ::orcadai::srv::t_add_decap_row {ref pin gnd pg args} { page $pg; return [::orcadai::db_add_decap_row $ref $pin $gnd $args] }

# Batch transaction (see batch.tcl): begin, mark each page before its first
# edit, roll back everything added, or end.
proc ::orcadai::srv::t_batch_begin {} { return [::orcadai::batch_begin] }
proc ::orcadai::srv::t_batch_mark {{pg ""}} { return [::orcadai::batch_mark [page $pg]] }
proc ::orcadai::srv::t_batch_rollback {} {
    set r [::orcadai::batch_rollback ::orcadai::srv::page]
    set parts {}
    foreach {pg n} $r { lappend parts "[::orcadai::jstr $pg]:$n" }
    return "{[join $parts ,]}"
}
proc ::orcadai::srv::t_batch_end {} { return [::orcadai::batch_end] }

# each argument: field \x1f op \x1f value
proc ::orcadai::srv::t_db_query {args} {
    set crit {}
    foreach a $args { lappend crit [split $a \x1f] }
    lassign [::orcadai::db_query $crit] n rows
    set out {}
    foreach d $rows { lappend out [jdict $d] }
    return "{\"total_matches\":$n,\"best\":\[[join $out ,]\]}"
}

proc ::orcadai::srv::t_refresh_db {} { return [::orcadai::db_build_cache] }

proc ::orcadai::srv::t_db_part {pn} {
    return [jdict [::orcadai::db_part $pn]]
}

# at: optional "x,y" placement point in database units
proc ::orcadai::srv::xy {at} {
    if {$at eq ""} { return {} }
    set v [split $at ,]
    if {[llength $v] != 2 || ![string is integer -strict [lindex $v 0]] || ![string is integer -strict [lindex $v 1]]} { error "at must be x,y in database units" }
    return $v
}
proc ::orcadai::srv::t_add_pullup   {ref pin pn rail {pg ""} {at ""}}   { page $pg; return [::orcadai::db_add pullup   $ref $pin $pn $rail [xy $at]] }
proc ::orcadai::srv::t_add_pulldown {ref pin pn gnd {pg ""} {at ""}}    { page $pg; return [::orcadai::db_add pulldown $ref $pin $pn $gnd [xy $at]] }
proc ::orcadai::srv::t_add_decap    {ref pin pn gnd {pg ""} {at ""}}    { page $pg; return [::orcadai::db_add decap    $ref $pin $pn $gnd [xy $at]] }
proc ::orcadai::srv::t_add_series   {ref pin pn newnet {pg ""} {at ""}} { page $pg; return [::orcadai::db_add series   $ref $pin $pn $newnet [xy $at]] }
proc ::orcadai::srv::t_remove_part  {ref {pg ""} {force 0}}     { page $pg; return [::orcadai::remove_two_pin $ref [string is true -strict $force]] }

proc ::orcadai::srv::t_new_design {name} { return [::orcadai::new_design $name] }
proc ::orcadai::srv::t_save_design {{pg ""}} { page $pg; return [::orcadai::save_design] }

# x, y in inches
proc ::orcadai::srv::t_place_part {lib part x y {rot 0} {mirror 0} {ref ""} {pg ""}} {
    set p [page $pg]
    foreach v [list $x $y] { if {![string is double -strict $v]} { error "x and y must be numbers (inches)" } }
    if {$rot ni {0 1 2 3}} { error "rotation must be 0, 1, 2 or 3 (quarter turns)" }
    set g [$p GetPhysicalGranularity]
    set dx [expr {int(round($x * $g / 10.0)) * 10}]
    set dy [expr {int(round($y * $g / 10.0)) * 10}]
    lassign [::orcadai::place_any $lib $part $dx $dy $rot [string is true -strict $mirror] $ref] r bbox pins
    set pj {}
    foreach q $pins {
        lassign $q num name hx hy
        lappend pj "{\"number\":[::orcadai::jstr $num],\"name\":[::orcadai::jstr $name],\"x\":[expr {$hx / double($g)}],\"y\":[expr {$hy / double($g)}]}"
    }
    lassign $bbox b1 b2 b3 b4
    return "{\"ref\":[::orcadai::jstr $r],\"body_inches\":\[[expr {$b1/double($g)}],[expr {$b2/double($g)}],[expr {$b3/double($g)}],[expr {$b4/double($g)}]\],\"pins\":\[[join $pj ,]\]}"
}

proc ::orcadai::srv::t_connect_pin {ref pin net kind {pg ""}} { page $pg; return [::orcadai::connect_to_net $ref $pin $net $kind] }
proc ::orcadai::srv::t_route_wire {ref1 pin1 ref2 pin2 {pg ""}} {
    page $pg
    set segs [::orcadai::route_pins $ref1 $pin1 $ref2 $pin2]
    return "OK wire $ref1.$pin1 -> $ref2.$pin2 drawn as [llength $segs] segment(s)"
}
# pins: REF.PIN separated by spaces or commas
proc ::orcadai::srv::t_route_net {pins {label ""} {pg ""}} {
    page $pg
    set l {}
    foreach p [split [string map {, " "} $pins] " "] { if {$p ne ""} { lappend l $p } }
    return [::orcadai::route_net $l $label]
}

# CaptureMate tools (page delete, net check, net rename, GPIO / connector list)
source -encoding utf-8 [file join $::orcadai::srv::dir captools.tcl]

# PDF export of the whole design (export_pdf; needs Ghostscript)
source -encoding utf-8 [file join $::orcadai::srv::dir PdfExport.tcl]

# drawing-style rules of the house style, and the ECO helpers
source -encoding utf-8 [file join $::orcadai::srv::dir StyleRules.tcl]
source -encoding utf-8 [file join $::orcadai::srv::dir EcoTools.tcl]

# engine helper commands callable from Claude (whitelist, see RunTools.tcl)
source -encoding utf-8 [file join $::orcadai::srv::dir RunTools.tcl]
# notes written on a page (eco.note, eco.note_del, page.note_ids); needs RunTools.tcl
if {[catch {source -encoding utf-8 [file join $::orcadai::srv::dir NoteTools.tcl]} ::orcadai::srv::note_err]} {
    puts "CaptureMate: NoteTools.tcl not loaded: $::orcadai::srv::note_err"
}

# repair and drawing commands that began as one-off scripts (FixTools.tcl, 0.7.18);
# needs RunTools.tcl and EcoTools.tcl. A load error must not stop the engine.
if {[catch {source -encoding utf-8 [file join $::orcadai::srv::dir FixTools.tcl]} ::orcadai::srv::fix_err]} {
    puts "CaptureMate: FixTools.tcl not loaded: $::orcadai::srv::fix_err"
}

# a row of IC pins filled in one go (BlockFill.tcl)
source -encoding utf-8 [file join $::orcadai::srv::dir BlockFill.tcl]

# 0.7.25: open_design, reload, lib.pins, eco.place_pin (MateTools.tcl); needs
# RunTools.tcl and EcoTools.tcl. A load error must not stop the engine.
if {[catch {source -encoding utf-8 [file join $::orcadai::srv::dir MateTools.tcl]} ::orcadai::srv::mate_err]} {
    puts "CaptureMate: MateTools.tcl not loaded: $::orcadai::srv::mate_err"
}
