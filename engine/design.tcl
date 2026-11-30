# design.tcl  -- OrCAD Capture 22.1
# Read-only dump of the connectivity of the whole active design: every page,
# every part (reference, value, Part_Number, location, pins with their net),
# power/ground symbols, off-page connectors, ports and net aliases.
# Pages are read straight from the database; none is opened, nothing is
# modified. The design-level index, queries and diff are done by the MCP
# server (orcad_mcp_server.js) from the JSON file written here.
#
# Usage (Capture Command Window):
#     source {<engine folder>/server.tcl}
#     ::orcadai::dump_design {<engine folder>/mcp_design.json}
#
# Requires read_page.tcl (jstr, cstr, pt, netname) - loaded by server.tcl.

proc ::orcadai::prop {obj name} {
    set c [DboTclHelper_sMakeCString $name]
    set v [DboTclHelper_sMakeCString]
    if {[catch {$obj GetEffectivePropStringValue $c $v}]} { return "" }
    return [DboTclHelper_sGetConstCharPtr $v]
}

proc ::orcadai::jlist {items} { return "\[[join $items ,]\]" }

proc ::orcadai::jxy {xy} {
    if {[llength $xy] != 2} { return "null,null" }
    return "[lindex $xy 0],[lindex $xy 1]"
}

# One page as a compact JSON object (arrays instead of objects for parts/pins):
#   parts: [ref, value, part_number, placed_by_engine, x, y, [[num, name, net, nc], ...]]
proc ::orcadai::page_conn_json {pg st schname} {
    variable errors
    set parts {}
    set npins 0
    set it [$pg NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set pins {}
        set pit [$inst NewPinsIter $st]
        set pin [$pit NextPin $st]
        while {$pin != "NULL"} {
            set nc 0
            catch {set nc [expr {[$pin GetIsNoConnect $st] ? 1 : 0}]}
            lappend pins "\[[jstr [cstr $pin GetPinNumber]],[jstr [cstr $pin GetPinName]],[jstr [netname $pin $st]],$nc\]"
            incr npins
            set pin [$pit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $pit}
        set placed [expr {[prop $inst ORCADAI_PLACED] eq "1" ? 1 : 0}]
        lappend parts "\[[jstr [cstr $inst GetReference]],[jstr [cstr $inst GetPartValue]],[jstr [prop $inst Part_Number]],$placed,[jxy [pt $inst GetLocation $st]],[jlist $pins]\]"
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}

    set aliases {}
    set nwires 0
    set it [$pg NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        incr nwires
        if {![catch {set ait [$w NewAliasesIter $st]}]} {
            set a [$ait NextAlias $st]
            while {$a != "NULL"} {
                lappend aliases [jstr [cstr $a GetName]]
                set a [$ait NextAlias $st]
            }
            catch {delete_DboWireAliasesIter $ait}
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}

    set syms {}
    foreach kind {global offpage port} {
        set names {}
        if {[catch {
            switch $kind {
                global  { set sit [$pg NewGlobalsIter $st];                          set next NextGlobal;           set del delete_DboPageGlobalsIter }
                offpage { set sit [$pg NewOffPageConnectorsIter $st $::IterDefs_ALL]; set next NextOffPageConnector; set del delete_DboPageOffPageConnectorsIter }
                port    { set sit [$pg NewPortsIter $st];                            set next NextPort;             set del delete_DboPagePortsIter }
            }
            set o [$sit $next $st]
            while {$o != "NULL"} {
                lappend names [jstr [cstr $o GetName]]
                set o [$sit $next $st]
            }
            catch {$del $sit}
        } msg]} {
            lappend errors "$kind: $msg"
        }
        dict set syms $kind [jlist $names]
    }

    set j "{\"name\":[jstr [cstr $pg GetName]],\"schematic\":[jstr $schname],\"wires\":$nwires"
    append j ",\"parts\":[jlist $parts]"
    append j ",\"aliases\":[jlist $aliases]"
    append j ",\"globals\":[dict get $syms global],\"offpages\":[dict get $syms offpage],\"ports\":[dict get $syms port]}"
    return [list $j [llength $parts] $npins]
}

proc ::orcadai::dump_design {outfile} {
    variable errors
    set errors {}
    set t0 [clock milliseconds]
    set st [DboState]
    if {[catch {set design [GetActivePMDesign]}] || $design eq "" || $design eq "NULL"} {
        error "no design is open in Capture"
    }
    set dpath [cstr $design GetName]
    set tmp "$outfile.tmp"
    set f [open $tmp w]
    fconfigure $f -encoding utf-8
    puts $f "{\"design\":[jstr $dpath],\"time\":[clock seconds],\"pages\":\["
    set npages 0; set nparts 0; set npins 0
    if {[catch {
        set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
        set v [$sit NextView $st]
        while {$v != "NULL"} {
            set sch [DboViewToDboSchematic $v]
            set schname [cstr $sch GetName]
            set pit [$sch NewPagesIter $st]
            set pg [$pit NextPage $st]
            while {$pg != "NULL"} {
                lassign [page_conn_json $pg $st $schname] j np nq
                puts $f "[expr {$npages ? {,} : {}}]$j"
                incr npages; incr nparts $np; incr npins $nq
                set pg [$pit NextPage $st]
            }
            catch {delete_DboSchematicPagesIter $pit}
            set v [$sit NextView $st]
        }
        catch {delete_DboLibViewsIter $sit}
    } msg]} {
        close $f
        catch {file delete $tmp}
        error "reading the design failed: $msg"
    }
    set errs {}
    foreach e [lsort -unique $errors] { lappend errs [jstr $e] }
    set ms [expr {[clock milliseconds] - $t0}]
    puts $f "\],\"read_ms\":$ms,\"errors\":[jlist $errs]}"
    close $f
    file rename -force $tmp $outfile
    return "{\"file\":[jstr $outfile],\"design\":[jstr $dpath],\"pages\":$npages,\"parts\":$nparts,\"pins\":$npins,\"read_ms\":$ms,\"errors\":[llength $errs]}"
}
