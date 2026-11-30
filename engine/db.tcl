# db.tcl  -- OrCAD Capture 22.1
# Part database access for the layout engine.
#
# The CIS Explorer keeps every search condition it is given and ANDs them, and
# there is no Tcl command to clear them. So the database is read once with a
# single condition (the approved status from site.tcl) and kept as a local cache;
# every search afterwards runs on that cache. Repeating the same single
# condition refreshes the cache.
#
#     source {<engine folder>/db.tcl}
#     ::orcadai::db_build_cache      ;# needs Place > Database Part open with an
#                                    ;# empty query, or only this same condition
#     ::orcadai::db_query {{Value = 10K} {{PCB Footprint} = R0402} {Tolerance = 1%}}
#     ::orcadai::db_part PN-10K-0402

source [file join [file dirname [info script]] template.tcl]
source -encoding utf-8 [file join [file dirname [info script]] site.tcl]

namespace eval ::orcadai {
    variable db_table [::orcadai::site::get db_table]
    variable db_raw   [file join [file dirname [info script]] cis_dump_raw.txt]
    variable db_cache [file join [file dirname [info script]] cis_cache.tsv]
    # columns kept in the cache
    variable db_cols {Part_Number Part_Status Mainstream Description Value Tolerance Characteristic
        Operating_Temp Part_Cat Cost_USD Schematic_Part {PCB Footprint} Package ProcessType
        Manufacture_Part_Number RoHS Replace_Part Suggest_Part}
    set db_cols [lreplace $db_cols 1 1 [::orcadai::site::get status_field]]
    # fields copied from the database row onto a placed part
    variable db_props {Part_Number Description Tolerance Characteristic {PCB Footprint} Package ProcessType Manufacture_Part_Number}
    # library server that is reachable from this PC
    variable symbol_root [::orcadai::site::get symbol_root]
    variable db_rows_mem
    variable db_loaded_at
    if {![info exists db_rows_mem]} { set db_rows_mem {}; set db_loaded_at "" }
}

# ------------------------------------------------------------------ cache

proc ::orcadai::db_build_cache {} {
    variable db_table
    variable db_raw
    variable db_cache
    variable db_cols
    if {[catch {IsCisExplorerOpen} open] || $open != 1} {
        error "CIS Explorer is not open: in Capture choose Place > Database Part, make sure its Query tab has no conditions (or only [::orcadai::site::get status_field] = [::orcadai::site::get status_value]), then retry"
    }
    set t0 [clock milliseconds]
    CisSelectTableForQuery $db_table
    set r [CISAddSearchQuery [::orcadai::site::get status_field] = [::orcadai::site::get status_value]]
    if {$r ne "Success"} { error "query condition rejected: $r" }
    CISExecuteQuery
    file delete -force $db_raw
    CISDumpExplorerView $db_raw
    if {![file exists $db_raw]} { error "the CIS Explorer did not write its result" }

    set f [open $db_raw r]
    set enc [::orcadai::site::get cis_encoding]
    fconfigure $f -encoding [expr {$enc ne "" ? $enc : [encoding system]}]
    set lines [split [read $f] \n]
    close $f
    set hdr {}
    foreach h [split [string trimright [lindex $lines 0] \r] \t] { lappend hdr [string trim $h] }
    set idx {}
    foreach c $db_cols {
        set i [lsearch -exact $hdr $c]
        if {$i < 0} { error "column '$c' not in the database view" }
        lappend idx $i
    }
    # a record starts with its row number; other lines continue the previous record
    set recs {}
    foreach l [lrange $lines 1 end] {
        set l [string trimright $l \r]
        if {[regexp {^\d+\s*\t} $l]} {
            lappend recs $l
        } elseif {[llength $recs] && [string trim $l] ne ""} {
            lset recs end "[lindex $recs end] $l"
        }
    }
    set rows {}
    foreach l $recs {
        set cells [split $l \t]
        set row {}
        foreach i $idx { lappend row [string map [list \t " " \n " "] [string trim [lindex $cells $i]]] }
        if {[lindex $row 1] ne [::orcadai::site::get status_value]} continue
        lappend rows $row
    }
    if {[llength $rows] == 0} {
        error "the query returned no approved parts; the CIS Explorer's Query tab probably still holds other conditions - delete them there and retry"
    }
    set f [open $db_cache.tmp w]
    fconfigure $f -encoding utf-8 -translation lf
    puts $f "# built [clock format [clock seconds] -format {%Y-%m-%d %H:%M}] from table $db_table"
    puts $f [join $db_cols \t]
    foreach row $rows { puts $f [join $row \t] }
    close $f
    file rename -force $db_cache.tmp $db_cache
    set ::orcadai::db_rows_mem {}
    db_load
    return "cached [llength $rows] approved parts in [expr {([clock milliseconds] - $t0) / 1000}] s"
}

proc ::orcadai::db_load {} {
    variable db_cache
    variable db_cols
    variable db_rows_mem
    variable db_loaded_at
    if {[llength $db_rows_mem]} { return [llength $db_rows_mem] }
    if {![file exists $db_cache]} { error "no part cache yet: run db_build_cache (refresh_parts_db) once" }
    set f [open $db_cache r]
    fconfigure $f -encoding utf-8
    gets $f stamp
    gets $f hdr
    set rows {}
    while {[gets $f l] >= 0} { lappend rows [split $l \t] }
    close $f
    if {$hdr ne [join $db_cols \t]} { error "part cache has different columns; rebuild it" }
    set db_rows_mem $rows
    set db_loaded_at [string range $stamp 2 end]
    return [llength $rows]
}

proc ::orcadai::db_info {} {
    variable db_cache
    if {![file exists $db_cache]} { return "no cache" }
    db_load
    return "[llength $::orcadai::db_rows_mem] approved parts, $::orcadai::db_loaded_at"
}

proc ::orcadai::db_row_dict {row} {
    variable db_cols
    set d [dict create]
    foreach c $db_cols v $row { dict set d $c $v }
    return $d
}

# ------------------------------------------------------------------ search

# criteria: list of {field op value}; op is one of
#   =        equal, ignoring case
#   ~        contains, ignoring case
#   !=       not equal, ignoring case
proc ::orcadai::db_rows {criteria} {
    variable db_cols
    db_load
    set tests {}
    foreach c $criteria {
        if {[llength $c] != 3} { error "bad condition '$c': expected {field op value}" }
        lassign $c f op v
        set i [lsearch -exact $db_cols $f]
        if {$i < 0} { error "unknown field '$f'; searchable fields: [join $db_cols {, }]" }
        if {$op ni {= ~ !=}} { error "unknown operator '$op'; use =, ~ (contains) or !=" }
        lappend tests $i $op [string tolower $v]
    }
    set out {}
    foreach row $::orcadai::db_rows_mem {
        set ok 1
        foreach {i op v} $tests {
            set x [string tolower [lindex $row $i]]
            switch -- $op {
                =  { if {$x ne $v} { set ok 0; break } }
                != { if {$x eq $v} { set ok 0; break } }
                ~  { if {[string first $v $x] < 0} { set ok 0; break } }
            }
        }
        if {$ok} { lappend out [db_row_dict $row] }
    }
    return $out
}

proc ::orcadai::db_sources {row} {
    set n 0
    foreach m [split [string map [list || \x01] [dict get $row Manufacture_Part_Number]] \x01] {
        if {[string trim $m] ne ""} { incr n }
    }
    return $n
}

# Candidates, best first: more manufacturer sources, then lower cost.
# Returns {total_matches list_of_dicts}.
proc ::orcadai::db_query {criteria {max 15}} {
    set out {}
    foreach row [db_rows $criteria] {
        set cost [dict get $row Cost_USD]
        if {![string is double -strict $cost]} { set cost 1e9 }
        lappend out [list [db_sources $row] $cost $row]
    }
    set n [llength $out]
    set out [lsort -real -index 1 $out]
    set out [lsort -integer -decreasing -index 0 $out]
    set res {}
    foreach o [lrange $out 0 [expr {$max - 1}]] {
        set row [lindex $o 2]
        set d [dict create]
        foreach k {Part_Number Description Value Tolerance Characteristic {PCB Footprint} Cost_USD Schematic_Part Mainstream} {
            dict set d $k [dict get $row $k]
        }
        dict set d sources [lindex $o 0]
        lappend res $d
    }
    return [list $n $res]
}

proc ::orcadai::db_part {pn} {
    set rows [db_rows [list [list Part_Number = $pn]]]
    if {[llength $rows] == 0} {
        # 0.7.28: a part number taken over from another design's cache (lib.export_cache)
        if {[info exists ::mate::alt_rows] && [dict exists $::mate::alt_rows $pn]} { return [dict get $::mate::alt_rows $pn] }
        error "part number $pn is not an approved part in the cache"
    }
    return [lindex $rows 0]
}

# Library (.olb) and package to place a database part's schematic symbol from.
# A part already on the page that uses the same symbol from the reachable
# server is preferred; otherwise the library is derived from the symbol name
# (10_R_0 -> <symbol_lib_prefix>10.OLB, see site.tcl).
proc ::orcadai::db_symbol {row} {
    variable symbol_root
    set sym [dict get $row Schematic_Part]
    if {$sym eq ""} { error "part [dict get $row Part_Number] has no Schematic_Part in the database" }
    set st [DboState]
    set page [GetActivePage]
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    set lib ""
    set pat "[string map {\\ \\\\} $symbol_root]*"
    while {$inst != "NULL" && $lib eq ""} {
        set pl [DboPartInstToDboPlacedInst $inst]
        if {$pl != "NULL"} {
            set l [cstr $pl GetSourceLibName]
            if {[cstr $pl GetSourcePackageName] eq $sym && [string match -nocase $pat $l]} { set lib $l }
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {$lib eq ""} {
        if {$symbol_root eq ""} { error "no symbol library server set: give symbol_root in site_config.tcl (see site_config.example.tcl)" }
        set lib "$symbol_root\\[::orcadai::site::get symbol_lib_prefix][lindex [split $sym _] 0].OLB"
    }
    return [list $lib $sym]
}

proc ::orcadai::db_props_of {row} {
    variable db_props
    if {[dict exists $row _props]} { return [dict get $row _props] }
    set out {}
    foreach k $db_props {
        if {[dict exists $row $k] && [dict get $row $k] ne ""} { lappend out $k [dict get $row $k] }
    }
    return $out
}

# Power connection spec using a symbol already on the page.
proc ::orcadai::rail {name} {
    if {[has_power_symbol $name]} { return [list power @copy "" $name] }
    # not on this page: use the same library symbol the design already uses
    # for this rail on another page
    set ls [design_power_symbol $name]
    if {$ls eq ""} { error "no '$name' power symbol anywhere in the design" }
    return [concat power $ls [list $name]]
}

# A symbol library path that exists on this PC: the path stored in the design
# when it is still there, else the library with the same file name in the
# Capture install (old designs often point at E:\CAPTURE9\...\CAPSYM.OLB).
proc ::orcadai::reachable_lib {lib} {
    if {[file exists $lib]} { return $lib }
    set tail [string tolower [file tail [string map {\\ /} $lib]]]
    set dirs {}
    catch { lappend dirs [file normalize [file join [file dirname [info nameofexecutable]] .. capture library]] }
    lappend dirs C:/Cadence/SPB_22.1/tools/capture/library
    foreach d $dirs {
        foreach f [glob -nocomplain -directory $d *] {
            if {[string tolower [file tail $f]] eq $tail} { return [file nativename $f] }
        }
    }
    error "symbol library $lib is not on this PC"
}

# Library and symbol name of the first power/ground symbol called $name in the
# active design, as {lib symbol}, or "" if the design has none.
proc ::orcadai::design_power_symbol {name} {
    set st [DboState]
    set d [GetActivePMDesign]
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v ne "NULL"} {
        set pit [[DboViewToDboSchematic $v] NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg ne "NULL"} {
            set git [$pg NewGlobalsIter $st]
            set g [$git NextGlobal $st]
            while {$g ne "NULL"} {
                if {[cstr $g GetName] eq $name} {
                    set gs [$g GetGlobalSymbol $st]
                    set c1 [DboTclHelper_sMakeCString]; set c2 [DboTclHelper_sMakeCString]
                    $gs GetSourceLibName $c1
                    $gs GetName $c2
                    catch {delete_DboPageGlobalsIter $git}
                    return [list [reachable_lib [DboTclHelper_sGetConstCharPtr $c1]] [DboTclHelper_sGetConstCharPtr $c2]]
                }
                set g [$git NextGlobal $st]
            }
            catch {delete_DboPageGlobalsIter $git}
            set pg [$pit NextPage $st]
        }
        set v [$sit NextView $st]
    }
    return ""
}

# ------------------------------------------------- database-driven commands

proc ::orcadai::db_add {kind ref pin pn args} {
    set row [db_part $pn]
    lassign [db_symbol $row] lib sym
    set value [dict get $row Value]
    set props [db_props_of $row]
    # args: <rail|ground|new net> ?{x y}? -- the optional point fixes the placement
    lassign $args other at
    switch $kind {
        pullup {
            set n [target_net_name $ref $pin ""]
            # like the engineers: join the page's pull-up column for this rail
            set note ""
            if {[llength $at] != 2 && $::orcadai::style::P(pull_column)} {
                set r [::orcadai::style::pull_to_column $ref $pin $lib $sym $value $other $props]
                if {[string match OK* $r]} { return $r }
                set note $r
            }
            set r [add_two_pin $ref $pin $lib $sym $value [rail $other] [list alias $n] $n 400 $props $at]
            return [expr {$note ne "" ? "$r  (column: $note)" : $r}]
        }
        pulldown {
            set n [target_net_name $ref $pin ""]
            set note ""
            if {[llength $at] != 2 && $::orcadai::style::P(pull_column)} {
                set r [::orcadai::style::pull_to_column $ref $pin $lib $sym $value $other $props]
                if {[string match OK* $r]} { return $r }
                set note $r
            }
            set r [add_two_pin $ref $pin $lib $sym $value [list alias $n] [list ground @copy "" $other] $n 400 $props $at]
            return [expr {$note ne "" ? "$r  (column: $note)" : $r}]
        }
        decap {
            return [add_decap $ref $pin $lib $sym $value $other 400 $props $at]
        }
        series {
            return [add_series $ref $pin $lib $sym $value $other "" 400 $props $at]
        }
        default { error "unknown kind '$kind'" }
    }
}
