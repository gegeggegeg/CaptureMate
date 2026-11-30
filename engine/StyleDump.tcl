# StyleDump.tcl -- CaptureMate: read-only geometry dump of a whole design, used
# to learn how engineers draw (orientation, spacing, symbols, labels).
#
#   source {<engine folder>/StyleDump.tcl}
#   ::style::dump {}                         ;# the active design
#   ::style::dump {D:/path/other.DSN}        ;# loads it read-only, then unloads
# Output: <engine folder>/style/<design>.json (one line per page)
#
# Never saves anything. Every getter is wrapped in catch.

namespace eval ::style {
    variable out_dir [file join [file dirname [file normalize [info script]]] style]
    variable errs {}
}

proc ::style::j {s} {
    return "\"[string map [list \\ \\\\ \" \\\" \n \\n \r {} \t { }] $s]\""
}
proc ::style::cs {obj method} {
    set c [DboTclHelper_sMakeCString]
    if {[catch {$obj $method $c}]} { return "" }
    return [DboTclHelper_sGetConstCharPtr $c]
}
proc ::style::pt {obj method st} {
    if {[catch {set p [$obj $method $st]}]} { return {null null} }
    return [list [DboTclHelper_sGetCPointX $p] [DboTclHelper_sGetCPointY $p]]
}
proc ::style::n {obj method st} {
    if {[catch {set v [$obj $method $st]}]} { return null }
    if {[string is double -strict $v]} { return $v }
    return null
}
proc ::style::n0 {obj method} {
    if {[catch {set v [$obj $method]}]} { return null }
    if {[string is double -strict $v]} { return $v }
    return null
}
proc ::style::bb {obj st {method GetOffsetBoundingBox}} {
    if {[catch {
        set b [$obj $method $st]
        set tl [DboTclHelper_sGetCRectTopLeft $b]
        set br [DboTclHelper_sGetCRectBottomRight $b]
        set r [list [DboTclHelper_sGetCPointX $tl] [DboTclHelper_sGetCPointY $tl] [DboTclHelper_sGetCPointX $br] [DboTclHelper_sGetCPointY $br]]
    }]} { return {null null null null} }
    return $r
}
proc ::style::prop {obj name} {
    set c [DboTclHelper_sMakeCString $name]
    set v [DboTclHelper_sMakeCString]
    if {[catch {$obj GetEffectivePropStringValue $c $v}]} { return "" }
    return [DboTclHelper_sGetConstCharPtr $v]
}
proc ::style::net {obj st} {
    if {[catch {set nn [$obj GetNet $st]}] || $nn eq "NULL"} { return "" }
    return [cs $nn GetNetName]
}
proc ::style::arr {l} { return "\[[join $l ,]\]" }

proc ::style::page_json {pg st sch} {
    # parts: [ref,value,pn,lib,pkg,x,y,rot,mirror,bx1,by1,bx2,by2,[pins],[texts]]
    #   pin:  [num,name,net,nc,hx,hy,sx,sy]
    #   text: [prop,x,y,rot,bx1,by1,bx2,by2,shown]
    set parts {}
    set it [$pg NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set pins {}
        set pit [$inst NewPinsIter $st]
        set pin [$pit NextPin $st]
        while {$pin != "NULL"} {
            set nc 0; catch {set nc [expr {[$pin GetIsNoConnect $st] ? 1 : 0}]}
            lappend pins [arr [list [j [cs $pin GetPinNumber]] [j [cs $pin GetPinName]] [j [net $pin $st]] $nc \
                {*}[pt $pin GetOffsetHotSpot $st] {*}[pt $pin GetOffsetStartPoint $st]]]
            set pin [$pit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $pit}
        set texts {}
        if {![catch {set dit [$inst NewDisplayPropsIter $st]}]} {
            set dp [$dit NextProp $st]
            while {$dp != "NULL"} {
                set nm [cs $dp GetName]
                set shown null
                catch {set shown [$dp GetDisplayType $st]}
                if {![string is integer -strict $shown]} { set shown null }
                lappend texts [arr [list [j $nm] {*}[pt $dp GetLocation $st] [n $dp GetRotation $st] {*}[bb $dp $st GetBoundingBox] $shown]]
                set dp [$dit NextProp $st]
            }
            catch {delete_DboDisplayPropsIter $dit}
        }
        set lib ""; set pkg ""
        catch {
            set pl [DboPartInstToDboPlacedInst $inst]
            set lib [cs $pl GetSourceLibName]
            set pkg [cs $pl GetSourcePackageName]
        }
        lappend parts [arr [list [j [cs $inst GetReference]] [j [cs $inst GetPartValue]] [j [prop $inst Part_Number]] \
            [j [file tail $lib]] [j $pkg] {*}[pt $inst GetLocation $st] [n $inst GetRotation $st] [n $inst GetMirror $st] \
            {*}[bb $inst $st] [arr $pins] [arr $texts]]]
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}

    # wires: [x1,y1,x2,y2,net,isbus]; aliases: [name,x,y,rot,wireIndex]
    set wires {}; set aliases {}
    set it [$pg NewWiresIter $st]
    set w [$it NextWire $st]
    set wi 0
    while {$w != "NULL"} {
        set bus 0; catch {set bus [expr {[$w GetObjectType] == $::DboBaseObject_BUS_WIRE ? 1 : 0}]}
        lappend wires [arr [list {*}[pt $w GetStartPoint $st] {*}[pt $w GetEndPoint $st] [j [cs $w GetNetName]] $bus]]
        if {![catch {set ait [$w NewAliasesIter $st]}]} {
            set a [$ait NextAlias $st]
            while {$a != "NULL"} {
                lappend aliases [arr [list [j [cs $a GetName]] {*}[pt $a GetLocation $st] [n $a GetRotation $st] $wi]]
                set a [$ait NextAlias $st]
            }
            catch {delete_DboWireAliasesIter $ait}
        }
        incr wi
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}

    # globals / offpages / ports: [name,lib,symbol,x,y,rot,mirror,hx,hy,bx1,by1,bx2,by2]
    set syms {}
    foreach {kind newc next del} {
        global  NewGlobalsIter           NextGlobal           delete_DboPageGlobalsIter
        offpage NewOffPageConnectorsIter NextOffPageConnector delete_DboPageOffPageConnectorsIter
        port    NewPortsIter             NextPort             delete_DboPagePortsIter
    } {
        set l {}
        catch {
            if {$kind eq "offpage"} { set sit [$pg $newc $st $::IterDefs_ALL] } else { set sit [$pg $newc $st] }
            set o [$sit $next $st]
            while {$o != "NULL"} {
                lappend l [arr [list [j [cs $o GetName]] [j [file tail [cs $o GetSourceLibName]]] [j [cs $o GetSourceSymbolName]] \
                    {*}[pt $o GetLocation $st] [n $o GetRotation $st] [n $o GetMirror $st] {*}[pt $o GetOffsetHotSpot $st] {*}[bb $o $st]]]
                set o [$sit $next $st]
            }
            catch {$del $sit}
        }
        dict set syms $kind [arr $l]
    }

    # notes and drawings: [kind,x,y,bx1,by1,bx2,by2,text] (box relative to x,y)
    set notes {}
    catch {
        set it [$pg NewCommentGraphicsIter $st]
        set g [$it NextCommentGraphic $st]
        while {$g != "NULL"} {
            # text is not read: casting a non-text graphic to a comment
            # text object corrupts Capture's memory
            set txt ""
            set ot null; catch {set ot [$g GetObjectType]}
            lappend notes [arr [list $ot {*}[pt $g GetLocation $st] {*}[bb $g $st] [j [string range $txt 0 160]]]]
            set g [$it NextCommentGraphic $st]
        }
        catch {delete_DboPageCommentGraphicsIter $it}
    }
    set tb {}
    catch {
        set it [$pg NewTitleBlocksIter $st]
        set t [$it NextTitleBlock $st]
        while {$t != "NULL"} { lappend tb [arr [bb $t $st]]; set t [$it NextTitleBlock $st] }
        catch {delete_DboPageTitleBlocksIter $it}
    }
    set size null
    catch {
        set ps [$pg GetPageSize $st]
        set size [arr [list [DboTclHelper_sGetCSizeCX $ps] [DboTclHelper_sGetCSizeCY $ps]]]
    }
    set psname ""
    catch {set psname [cs $pg GetPageSizeName]}
    return "{\"page\":[j [cs $pg GetName]],\"schematic\":[j $sch],\"size\":$size,\"size_name\":[j $psname],\"titleblocks\":[arr $tb],\"parts\":[arr $parts],\"wires\":[arr $wires],\"aliases\":[arr $aliases],\"globals\":[dict get $syms global],\"offpages\":[dict get $syms offpage],\"ports\":[dict get $syms port],\"notes\":[arr $notes]}"
}

proc ::style::load {path} {
    set st [DboState]
    set sess $::DboSession_s_pDboSession
    set c [DboTclHelper_sMakeCString [file nativename $path]]
    set d NULL
    if {[catch {set d [DboSession_GetDesignAndSchematics $sess $c $st]} e1]} {
        if {[catch {set d [$sess GetDesignAndSchematics $c $st]} e2]} { error "cannot load $path: $e1 / $e2" }
    }
    if {$d eq "NULL" || $d eq ""} { error "cannot load $path" }
    return $d
}

proc ::style::dump {{path ""}} {
    variable out_dir
    file mkdir $out_dir
    set st [DboState]
    set t0 [clock milliseconds]
    set loaded 0
    if {$path eq ""} {
        set d [GetActivePMDesign]
        if {$d eq "NULL" || $d eq ""} { error "no active design" }
    } else {
        # an already open design is read where it is
        set d ""
        catch {
            set a [GetActivePMDesign]
            if {$a ne "NULL" && [string equal -nocase [file normalize [cs $a GetName]] [file normalize $path]]} { set d $a }
        }
        if {$d eq ""} { set d [load $path]; set loaded 1 }
    }
    set dname [cs $d GetName]
    set base [regsub -all {[^A-Za-z0-9_.-]} [file rootname [file tail $dname]] _]
    set outfile [file join $out_dir $base.json]
    set f [open $outfile.tmp w]
    fconfigure $f -encoding utf-8
    puts $f "{\"design\":[j $dname],\"time\":[clock seconds],\"pages\":\["
    set np 0
    set rc [catch {
        set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
        set v [$sit NextView $st]
        while {$v != "NULL"} {
            set sch [DboViewToDboSchematic $v]
            set schn [cs $sch GetName]
            set pit [$sch NewPagesIter $st]
            set pg [$pit NextPage $st]
            while {$pg != "NULL"} {
                puts $f "[expr {$np ? {,} : {}}][page_json $pg $st $schn]"
                incr np
                set pg [$pit NextPage $st]
            }
            catch {delete_DboSchematicPagesIter $pit}
            set v [$sit NextView $st]
        }
        catch {delete_DboLibViewsIter $sit}
    } msg]
    puts $f "\]}"
    close $f
    catch {DboTclHelper_sReleaseAllCreatedPtrs}
    if {$loaded} { catch {DboSession_RemoveDesign $::DboSession_s_pDboSession $d} }
    if {$rc} { error "dump failed after $np pages: $msg" }
    file rename -force $outfile.tmp $outfile
    return "STYLE_DUMP $outfile pages=$np [file size $outfile] bytes [expr {([clock milliseconds]-$t0)/1000}] s"
}
