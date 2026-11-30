# read_page.tcl  -- OrCAD Capture 22.1
# Reads the active schematic page and writes parts, pins, wires, aliases and
# power/ground/off-page/port symbols to a JSON file.  Read-only: it never
# modifies the design.
#
# Usage (in the Capture Command Window, with a schematic page active):
#     source {<engine folder>/read_page.tcl}
#     ::orcadai::dump_page {<engine folder>/page.json}
#
# Coordinates are database units as returned by Capture (1/100 inch on an
# inch-based page).  Every Capture call is wrapped in catch so one unsupported
# getter does not abort the whole dump; failures are listed under "errors".

namespace eval ::orcadai {
    variable errors {}
}

proc ::orcadai::jstr {s} {
    set s [string map [list "\\" "\\\\" "\"" "\\\"" "\n" "\\n" "\r" "\\r" "\t" "\\t"] $s]
    return "\"$s\""
}

# Call "$obj $method <CString>" and return the string, or "" on failure.
proc ::orcadai::cstr {obj method} {
    variable errors
    set c [DboTclHelper_sMakeCString]
    if {[catch {$obj $method $c} msg]} {
        lappend errors "$method: $msg"
        return ""
    }
    return [DboTclHelper_sGetConstCharPtr $c]
}

# Call "$obj $method $status" expecting a CPoint; return {x y} or {} on failure.
proc ::orcadai::pt {obj method st} {
    variable errors
    if {[catch {set p [$obj $method $st]} msg]} {
        lappend errors "$method: $msg"
        return {}
    }
    return [list [DboTclHelper_sGetCPointX $p] [DboTclHelper_sGetCPointY $p]]
}

proc ::orcadai::jpt {xy} {
    if {[llength $xy] != 2} { return "null" }
    return "\[[lindex $xy 0],[lindex $xy 1]\]"
}

# Call "$obj $method $status" expecting a number; return it or "null".
proc ::orcadai::num {obj method st} {
    variable errors
    if {[catch {set v [$obj $method $st]} msg]} {
        lappend errors "$method: $msg"
        return "null"
    }
    if {[string is double -strict $v]} { return $v }
    return [jstr $v]
}

proc ::orcadai::netname {obj st} {
    if {[catch {set n [$obj GetNet $st]}]} { return "" }
    if {$n == "NULL"} { return "" }
    return [cstr $n GetNetName]
}

proc ::orcadai::jbbox {obj st} {
    variable errors
    if {[catch {
        set bb [$obj GetOffsetBoundingBox $st]
        set tl [DboTclHelper_sGetCRectTopLeft $bb]
        set br [DboTclHelper_sGetCRectBottomRight $bb]
        set r "\[[DboTclHelper_sGetCPointX $tl],[DboTclHelper_sGetCPointY $tl],[DboTclHelper_sGetCPointX $br],[DboTclHelper_sGetCPointY $br]\]"
    } msg]} {
        lappend errors "bbox: $msg"
        return "null"
    }
    return $r
}

proc ::orcadai::pins_json {inst st} {
    set out {}
    set it [$inst NewPinsIter $st]
    set pin [$it NextPin $st]
    while {$pin != "NULL"} {
        set net [netname $pin $st]
        set item "{\"number\":[jstr [cstr $pin GetPinNumber]]"
        append item ",\"name\":[jstr [cstr $pin GetPinName]]"
        append item ",\"hotspot\":[jpt [pt $pin GetOffsetHotSpot $st]]"
        append item ",\"start\":[jpt [pt $pin GetOffsetStartPoint $st]]"
        append item ",\"net\":[expr {$net eq "" ? "null" : [jstr $net]}]"
        append item ",\"no_connect\":[num $pin GetIsNoConnect $st]}"
        lappend out $item
        set pin [$it NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $it}
    return "\[[join $out ,]\]"
}

proc ::orcadai::parts_json {page st} {
    set out {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set item "{\"ref\":[jstr [cstr $inst GetReference]]"
        append item ",\"value\":[jstr [cstr $inst GetPartValue]]"
        append item ",\"lib\":[jstr [cstr $inst GetSourceLibName]]"
        append item ",\"loc\":[jpt [pt $inst GetLocation $st]]"
        append item ",\"rotation\":[num $inst GetRotation $st]"
        append item ",\"mirror\":[num $inst GetMirror $st]"
        append item ",\"bbox\":[jbbox $inst $st]"
        append item ",\"pins\":[pins_json $inst $st]}"
        lappend out $item
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    return "\[[join $out ,\n]\]"
}

proc ::orcadai::wires_json {page st aliasVar} {
    upvar $aliasVar aliases
    set out {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        set net [cstr $w GetNetName]
        set item "{\"id\":[num $w GetId $st]"
        append item ",\"start\":[jpt [pt $w GetStartPoint $st]]"
        append item ",\"end\":[jpt [pt $w GetEndPoint $st]]"
        append item ",\"net\":[jstr $net]}"
        lappend out $item
        if {![catch {set ait [$w NewAliasesIter $st]}]} {
            set a [$ait NextAlias $st]
            while {$a != "NULL"} {
                lappend aliases "{\"name\":[jstr [cstr $a GetName]],\"loc\":[jpt [pt $a GetLocation $st]],\"rotation\":[num $a GetRotation $st],\"wire_id\":[num $w GetId $st]}"
                set a [$ait NextAlias $st]
            }
            catch {delete_DboWireAliasesIter $ait}
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    return "\[[join $out ,\n]\]"
}

# Power/ground symbols, off-page connectors and hierarchical ports.
proc ::orcadai::symbols_json {page st kind} {
    variable errors
    set out {}
    if {[catch {
        switch $kind {
            global  { set it [$page NewGlobalsIter $st];                         set next NextGlobal;           set del delete_DboPageGlobalsIter }
            offpage { set it [$page NewOffPageConnectorsIter $st $::IterDefs_ALL]; set next NextOffPageConnector; set del delete_DboPageOffPageConnectorsIter }
            port    { set it [$page NewPortsIter $st];                           set next NextPort;             set del delete_DboPagePortsIter }
        }
        set o [$it $next $st]
        while {$o != "NULL"} {
            set item "{\"name\":[jstr [cstr $o GetName]]"
            append item ",\"loc\":[jpt [pt $o GetLocation $st]]"
            append item ",\"hotspot\":[jpt [pt $o GetOffsetHotSpot $st]]"
            append item ",\"bbox\":[jbbox $o $st]}"
            lappend out $item
            set o [$it $next $st]
        }
        catch {$del $it}
    } msg]} {
        lappend errors "$kind: $msg"
    }
    return "\[[join $out ,\n]\]"
}

proc ::orcadai::dump_page {outfile} {
    variable errors
    set errors {}
    set st [DboState]
    set page [GetActivePage]
    if {$page == "NULL" || $page eq ""} {
        error "No active schematic page. Click on a schematic page tab first."
    }
    set aliases {}
    set json "{\n"
    append json "\"page\":[jstr [cstr $page GetName]],\n"
    catch {append json "\"schematic\":[jstr [cstr [$page GetOwner] GetName]],\n"}
    catch {append json "\"is_metric\":[$page GetIsMetric],\n"}
    catch {append json "\"physical_granularity\":[$page GetPhysicalGranularity],\n"}
    append json "\"parts\":[parts_json $page $st],\n"
    append json "\"wires\":[wires_json $page $st aliases],\n"
    append json "\"aliases\":\[[join $aliases ,\n]\],\n"
    append json "\"globals\":[symbols_json $page $st global],\n"
    append json "\"offpages\":[symbols_json $page $st offpage],\n"
    append json "\"ports\":[symbols_json $page $st port],\n"
    set errs {}
    foreach e [lsort -unique $errors] { lappend errs [jstr $e] }
    append json "\"errors\":\[[join $errs ,]\]\n}\n"
    set f [open $outfile w]
    fconfigure $f -encoding utf-8
    puts -nonewline $f $json
    close $f
    return "wrote $outfile ([string length $json] bytes, [llength [lsort -unique $errors]] getter errors)"
}
