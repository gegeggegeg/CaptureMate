# captools.tcl -- CaptureMate tools for the engine server (server.tcl).
#
# Loads the four Capture tools (PageTool, NetCheck, NetRename, PinList) without
# their menus and exposes them to Claude:
#   net_check        read-only connectivity check
#   net_rename       preview / apply rule-based net renames (write guard)
#   pin_list_parts   chips and connectors of the design
#   pin_list         export the GPIO table / connector list to .xlsx
#   delete_page      delete a page and renumber the rest (write guard)
#   cap_check        MLCCs that are not X7R, locations, replacement candidates
#   cap_replace      write replacement capacitor part numbers (write guard)
#   cap_set_nl       add / remove the NL marking on part values (write guard)
# The same files also work as stand-alone Capture tools (Tools menu).

set ::capturemate_nomenu 1
foreach f {PageTool.tcl NetCheck.tcl NetRename.tcl PinList.tcl CapReplace.tcl} {
    source -encoding utf-8 [file join [file dirname [info script]] $f]
}
unset ::capturemate_nomenu

namespace eval ::orcadai::srv {
    dict set tools net_check      {0 1}
    dict set tools net_rename     {3 5}
    dict set tools pin_list_parts {0 0}
    dict set tools pin_list       {5 5}
    dict set tools delete_page    {1 1}
    dict set tools cap_check      {0 2}
    dict set tools cap_replace    {1 3}
    dict set tools cap_set_nl     {2 2}
}

proc ::orcadai::srv::jl {list} {
    set out {}
    foreach x $list { lappend out [::orcadai::jstr $x] }
    return "\[[join $out ,]\]"
}

proc ::orcadai::srv::active_design_path {} {
    if {[catch {set d [GetActivePMDesign]}] || $d eq "" || $d eq "NULL"} { error "no design is open in Capture" }
    return [::orcadai::cstr $d GetName]
}

# checks: comma list of offpage,similar,typo,single,dangling,empty,unconnected,byname
# ("" = the default set, "all" = every check)
proc ::orcadai::srv::t_net_check {{checks ""}} {
    foreach k $::netcheck::order { set ::netcheck::on($k) [expr {[lsearch {unconnected byname} $k] < 0}] }
    if {$checks eq "all"} {
        foreach k $::netcheck::order { set ::netcheck::on($k) 1 }
    } elseif {$checks ne ""} {
        foreach k $::netcheck::order { set ::netcheck::on($k) 0 }
        foreach k [split $checks ,] {
            set k [string trim $k]
            if {[lsearch -exact $::netcheck::order $k] < 0} { error "unknown check '$k' (use [join $::netcheck::order ,])" }
            set ::netcheck::on($k) 1
        }
    }
    set n [::netcheck::read_design]
    set f [::netcheck::run_checks]
    set rows {}
    foreach x $f { lappend rows [jl $x] }
    set on {}
    foreach k $::netcheck::order { if {$::netcheck::on($k)} { lappend on $k } }
    return "{\"design\":[::orcadai::jstr $::netcheck::design],\"pages\":$n,\"checks\":[jl $on],\"findings\":\[[join $rows ,]\]}"
}

proc ::orcadai::srv::plan_json {p} {
    set groups [dict create]
    foreach c [dict get $p changes] {
        lassign $c kind page old new
        dict lappend groups $old [list $kind $page $new]
    }
    set g {}
    dict for {old list} $groups {
        set cnt [dict create]; set pages [dict create]
        foreach x $list { dict incr cnt [lindex $x 0]; dict set pages [lindex $x 1] 1 }
        set c {}
        dict for {k v} $cnt { lappend c "[::orcadai::jstr $k]:$v" }
        lappend g "{\"old\":[::orcadai::jstr $old],\"new\":[::orcadai::jstr [lindex $list 0 2]],\"objects\":[llength $list],\"by_kind\":{[join $c ,]},\"pages\":[jl [lsort -dictionary [dict keys $pages]]]}"
    }
    return "\"renames\":\[[join $g ,]\],\"objects\":[llength [dict get $p changes]],\"errors\":[jl [dict get $p errors]],\"warnings\":[jl [dict get $p warnings]],\"skipped\":[jl [dict get $p skipped]]"
}

# rules: "OLD => NEW" lines; mode exact|text|regex; nocase 0/1;
# apply 0/1 (default 0 = preview); backup 0/1 (default 1)
proc ::orcadai::srv::t_net_rename {rules mode nocase {apply 0} {backup 1}} {
    if {[lsearch {exact text regex} $mode] < 0} { error "mode must be exact, text or regex" }
    set r [::netrename::parse_rules $rules]
    if {!$apply} {
        set p [::netrename::make_plan $r $mode $nocase]
        return "{\"design\":[::orcadai::jstr $::netrename::designPath],\"applied\":0,[plan_json $p]}"
    }
    ::orcadai::pg_guard [active_design_path]
    set res [::netrename::apply_plan $r $mode $nocase $backup]
    return "{\"design\":[::orcadai::jstr $::netrename::designPath],\"applied\":1,[plan_json [dict get $res plan]],\"done\":[dict get $res done],\"page_nets\":[dict get $res netDone],\"failed\":[jl [dict get $res failed]],\"left\":[jl [dict get $res left]],\"notes\":[jl [dict get $res notes]],\"backup\":[::orcadai::jstr [dict get $res backup]]}"
}

proc ::orcadai::srv::t_pin_list_parts {} {
    ::pinlist::read_design
    set chips {}
    foreach c [::pinlist::chips] {
        lassign $c ref value np ng
        lappend chips "\[[::orcadai::jstr $ref],[::orcadai::jstr $value],$np,$ng,[expr {[::pinlist::is_ec $ref] ? 1 : 0}]\]"
    }
    set conns {}
    foreach ref [::pinlist::connectors] {
        set pd $::pinlist::parts($ref)
        lappend conns "\[[::orcadai::jstr $ref],[::orcadai::jstr [dict get $pd value]],[::orcadai::jstr [dict get $pd pn]],[::pinlist::npins $ref],[::pinlist::loaded $ref]\]"
    }
    return "{\"design\":[::orcadai::jstr $::pinlist::design],\"chips\":\[[join $chips ,]\],\"connectors\":\[[join $conns ,]\]}"
}

# path: .xlsx to write; chips / conns: comma lists ("all" for every
# connector, "gpio" for every chip with GPIO pins); gpio_only 0/1; board name
proc ::orcadai::srv::t_pin_list {path chips conns gpioOnly board} {
    ::pinlist::read_design
    set refs {}
    if {$chips eq "gpio"} {
        foreach c [::pinlist::chips] { if {[lindex $c 3] > 0} { lappend refs [lindex $c 0] } }
    } elseif {$chips ne ""} {
        foreach r [split $chips ,] {
            set r [string trim $r]
            if {![info exists ::pinlist::parts($r)]} { error "part '$r' is not in the design" }
            lappend refs $r
        }
    }
    set cl {}
    if {$conns eq "all"} {
        set cl [::pinlist::connectors]
    } elseif {$conns ne ""} {
        foreach r [split $conns ,] {
            set r [string trim $r]
            if {![info exists ::pinlist::parts($r)]} { error "part '$r' is not in the design" }
            lappend cl $r
        }
    }
    if {$board eq ""} { set board [regsub {[-_]A\d+$} [file rootname [file tail $::pinlist::design]] ""] }
    if {$path eq ""} {
        set path [file join $::orcadai::srv::dir exports "[file rootname [file tail $::pinlist::design]]_PinList_[clock format [clock seconds] -format %Y%m%d_%H%M].xlsx"]
    }
    if {[string tolower [file extension $path]] ne ".xlsx"} { append path .xlsx }
    file mkdir [file dirname $path]
    return [::pinlist::export $path $refs $cl $gpioOnly $board]
}

# which: page name or page number. Closes the page windows, deletes the page
# and renumbers the rest (engine renumber_pages).
proc ::orcadai::srv::t_delete_page {which} {
    set path [active_design_path]
    ::orcadai::pg_guard $path
    lassign [::pagetool::read_design] design dpath schs pages
    ::pagetool::one_schematic $schs
    ::pagetool::require_clean $pages
    if {[llength $pages] < 2} { error "the design has one page only" }
    set target ""
    foreach p $pages {
        if {[dict get $p name] eq $which || ([string is integer -strict $which] && [dict get $p num] == $which)} { set target $p }
    }
    if {$target eq ""} { error "page '$which' not found" }
    set name [dict get $target name]
    set num [dict get $target num]
    ::pagetool::delete_page_now $target $pages
    set ren [::orcadai::renumber_pages]
    return "{\"deleted\":[::orcadai::jstr $name],\"number\":$num,\"renumber\":$ren}"
}

# derate: % (default 80); export: optional .xlsx/.csv path for the location list
proc ::orcadai::srv::t_cap_check {{derate 80} {export ""}} {
    if {$derate ne ""} { set ::capreplace::derate $derate }
    ::capreplace::analyse
    set gs {}
    foreach s $::capreplace::status_order {
        dict for {pn g} $::capreplace::groups {
            if {[dict get $g status] ne $s} continue
            set row [dict get $g row]
            set rl {}
            foreach ref [dict get $g refs] {
                lassign [::capreplace::loc_check $pn $ref] ok why
                set locs {}
                foreach x [dict get $::capreplace::refs($ref) locs] {
                    lassign $x page px py
                    lappend locs "\[[::orcadai::jstr $page],[expr {$px eq "" ? "null" : $px}],[expr {$py eq "" ? "null" : $py}]\]"
                }
                lappend rl "{\"ref\":[::orcadai::jstr $ref],\"locs\":\[[join $locs ,]\],\"nets\":[jl [dict get $::capreplace::refs($ref) nets]],\"rail\":[::orcadai::jstr [dict get [set ri [::capreplace::rail_info $ref]] v]],\"rail_loaded\":[::orcadai::jstr [dict get $ri v0]],\"boost\":[dict get $ri boost],\"rail_src\":[::orcadai::jstr [dict get $ri why]],\"tick\":$::capreplace::inc($ref),\"why\":[::orcadai::jstr $why]}"
            }
            set cl {}
            foreach c [lrange [dict get $g cands] 0 7] {
                lassign $c r fl
                lappend cl "{\"pn\":[::orcadai::jstr [dict get $r Part_Number]],\"desc\":[::orcadai::jstr [dict get $r Description]],\"fp\":[::orcadai::jstr [dict get $r {PCB Footprint}]],\"direct\":[::capreplace::direct $fl],\"flags\":[jl [lmap f $fl {lindex $f 1}]],\"sources\":[::capreplace::sources $r],\"cost\":[::orcadai::jstr [dict get $r Cost_USD]]}"
            }
            lappend gs "{\"pn\":[::orcadai::jstr $pn],\"desc\":[::orcadai::jstr [dict get $row Description]],\"fp\":[::orcadai::jstr [dict get $row {PCB Footprint}]],\"value\":[::orcadai::jstr [dict get $row Value]],\"status\":[::orcadai::jstr $s],\"choice\":[::orcadai::jstr [dict get $g choice]],\"refs\":\[[join $rl ,]\],\"cands\":\[[join $cl ,]\]}"
        }
    }
    set out ""
    if {$export ne ""} {
        file mkdir [file dirname $export]
        set out [::capreplace::export $export]
    }
    return "{\"design\":[::orcadai::jstr $::capreplace::design],\"cache\":[::orcadai::jstr $::capreplace::cacheInfo],\"derate\":$::capreplace::derate,\"export\":[::orcadai::jstr $out],\"groups\":\[[join $gs ,]\]}"
}

# items, separated by spaces / commas / new lines:
#   REF=PN        one location
#   OLD>NEW       every location of part number OLD
#   OLD>>NEW      the locations of OLD that pass the voltage check for NEW
#                 (the ones cap_check / the dialog would tick)
# derate: % for the voltage check; backup 0/1 (default 1)
proc ::orcadai::srv::t_cap_replace {items {backup 1} {derate ""}} {
    ::orcadai::pg_guard [active_design_path]
    if {$derate ne ""} { set ::capreplace::derate $derate }
    set l {}
    set rules {}
    foreach x [split [string map {, " " \n " "} $items] " "] {
        if {$x eq ""} continue
        if {[regexp {^([^=>]+)(>>?)(.+)$} $x -> old op new]} { lappend rules [list $old $op $new]; continue }
        if {![regexp {^([^=]+)=(.+)$} $x -> ref pn]} { error "bad item '$x' (use REF=PN, OLD>NEW or OLD>>NEW)" }
        lappend l [list $ref $pn]
    }
    if {[llength $rules]} {
        ::capreplace::analyse
        foreach r $rules {
            lassign $r old op new
            if {![dict exists $::capreplace::groups $old]} { error "$old is not a non-X7R capacitor part number of this design" }
            if {[::capreplace::cand_row $old $new] eq ""} { error "$new is not a candidate for $old (same capacitance, X7R/X7S)" }
            ::capreplace::set_choice $old $new
            foreach ref [dict get $::capreplace::groups $old refs] {
                if {$op eq ">" || $::capreplace::inc($ref)} { lappend l [list $ref $new] }
            }
        }
    }
    if {![llength $l]} { error "nothing to replace" }
    set r [::capreplace::replace_parts $l $backup]
    set rep {}
    foreach x [dict get $r report] {
        lassign $x ref page old new val
        lappend rep "\[[::orcadai::jstr $ref],[::orcadai::jstr $page],[::orcadai::jstr $old],[::orcadai::jstr $new],[::orcadai::jstr $val]\]"
    }
    return "{\"done\":[dict get $r done],\"failed\":[jl [dict get $r failed]],\"backup\":[::orcadai::jstr [dict get $r backup]],\"report\":\[[join $rep ,]\]}"
}

# refs: space or comma separated; mode: add | remove
proc ::orcadai::srv::t_cap_set_nl {refs mode} {
    ::orcadai::pg_guard [active_design_path]
    set l {}
    foreach x [split [string map {, " " \n " "} $refs] " "] { if {$x ne ""} { lappend l $x } }
    if {![llength $l]} { error "no reference given" }
    set r [::capreplace::set_nl $l $mode]
    set rep {}
    foreach x [dict get $r report] {
        lassign $x ref page old new
        lappend rep "\[[::orcadai::jstr $ref],[::orcadai::jstr $page],[::orcadai::jstr $old],[::orcadai::jstr $new]\]"
    }
    return "{\"done\":[dict get $r done],\"skipped\":[jl [dict get $r skipped]],\"failed\":[jl [dict get $r failed]],\"report\":\[[join $rep ,]\]}"
}
