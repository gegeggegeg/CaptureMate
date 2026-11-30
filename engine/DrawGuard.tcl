# DrawGuard.tcl -- CaptureMate engine 0.7.17
# Checks made before Capture is asked to draw anything, so that it never stops
# on a modal error dialog (a dialog blocks Tcl, and with it the whole engine,
# until somebody clicks OK), and the drawing helpers added while redrawing a
# schematic from a PDF:
#
#   ::orcadai::page_box          page           page extent in database units
#   ::orcadai::page_check        page x1 y1 x2 y2 what
#   ::orcadai::check_lib_part    lib name       library file and symbol present?
#   ::orcadai::label_pin_net     ref pin net    name the net a wired pin is on
#   ::orcadai::join_pin_to_wire  ref pin ?max?  straight stub from a pin onto a wire (T)
#   ::orcadai::wire_delete       x y            delete the one wire through (x,y)
#
# Database units are 1/100 inch on an inch page.

namespace eval ::orcadai {
    # library path -> {packages symbols} names, filled on first use
    variable libnames
    if {![info exists libnames]} { array set libnames {} }
    # lib|symbol -> body box relative to the placement point, learned on placement
    variable shape
    if {![info exists shape]} { array set shape {} }
}

# ------------------------------------------------------------- page extent

# {W H} in database units, or "" when it cannot be read (metric page, old API).
proc ::orcadai::page_box {page} {
    if {[catch {
        if {[$page GetIsMetric]} { error metric }
        set g [$page GetPhysicalGranularity]
        set w [expr {int([$page GetPageWidth] * $g / 1000.0)}]
        set h [expr {int([$page GetPageHeight] * $g / 1000.0)}]
    }]} { return "" }
    if {$w <= 0 || $h <= 0} { return "" }
    return [list $w $h]
}

# Errors (before anything is drawn) when the box leaves the page.
proc ::orcadai::page_check {page x1 y1 x2 y2 what} {
    set b [page_box $page]
    if {$b eq ""} return
    lassign $b w h
    if {min($x1,$x2) < 0 || min($y1,$y2) < 0 || max($x1,$x2) > $w || max($y1,$y2) > $h} {
        set g [$page GetPhysicalGranularity]
        set nm ""
        catch {set nm " ([cstr $page GetSizeName] size)"}
        error "OFF PAGE: $what ($x1,$y1)-($x2,$y2) would leave the page, which is 0..$w x 0..$h$nm = [format %.1f [expr {$w / double($g)}]] x [format %.1f [expr {$h / double($g)}]] in; nothing drawn"
    }
}

# ------------------------------------------------------------- libraries

proc ::orcadai::open_lib {path} {
    set st [DboState]
    set sess $::DboSession_s_pDboSession
    set c [DboTclHelper_sMakeCString $path]
    set l NULL
    if {[catch {set l [DboSession_GetLib $sess $c $st]}]} {
        catch {set l [$sess GetLib $c $st]}
    }
    return $l
}

# {packages symbols}: names in a library; "" lists when they cannot be read.
proc ::orcadai::lib_names {path} {
    variable libnames
    set key [string tolower [file normalize $path]]
    if {[info exists libnames($key)]} { return $libnames($key) }
    set st [DboState]
    set l [open_lib $path]
    set res [list {} {}]
    if {$l ne "NULL" && $l ne ""} {
        set i 0
        foreach {newit next del} {NewPackagesIter NextPackage delete_DboLibPackagesIter NewSymbolsIter NextSymbol delete_DboLibSymbolsIter} {
            set names {}
            catch {
                set it [$l $newit $st]
                set o [$it $next $st]
                while {$o != "NULL"} { lappend names [string tolower [cstr $o GetName]]; set o [$it $next $st] }
                catch {$del $it}
            }
            lset res $i $names
            incr i
        }
    }
    # only remember a library that could be read
    if {[llength [lindex $res 0]] || [llength [lindex $res 1]]} { set libnames($key) $res }
    return $res
}

# Errors when Capture could not place 'name' from 'lib' (it would stop on the
# dialog "Unable to place object"). A library that cannot be read through the
# database API is let through: the check never blocks what Capture can do.
proc ::orcadai::check_lib_part {lib name} {
    if {$lib eq "@copy"} return
    if {![file exists $lib]} {
        # Capture may still place it from the design cache when the design
        # already uses that symbol: only block a symbol it has never seen
        set used ""
        catch {set used [::eco::lib_in_design $name]}
        if {$used ne ""} return
        error "LIBRARY NOT FOUND: '$lib' does not exist or cannot be reached (network share / CIS library path); '$name' not placed"
    }
    lassign [lib_names $lib] pk sy
    if {![llength $pk] && ![llength $sy]} return
    set n [string tolower $name]
    if {[lsearch -exact $pk $n] < 0 && [lsearch -exact $sy $n] < 0} {
        error "SYMBOL NOT FOUND: '$name' is not in $lib; not placed"
    }
}

# 1 if the library has a symbol / package of that name ("" = cannot tell -> 1)
proc ::orcadai::lib_has {lib name} {
    if {[catch {check_lib_part $lib $name}]} { return 0 }
    return 1
}

# ------------------------------------------------------------- wires

# {id x1 y1 x2 y2 net} for every wire of the page
proc ::orcadai::page_wires {page st} {
    set out {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        lappend out [concat [$w GetId $st] [pt $w GetStartPoint $st] [pt $w GetEndPoint $st] [list [cstr $w GetNetName]]]
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    return $out
}

proc ::orcadai::on_seg {x y x1 y1 x2 y2} {
    if {$x1 == $x2} { return [expr {$x == $x1 && $y >= min($y1,$y2) && $y <= max($y1,$y2)}] }
    if {$y1 == $y2} { return [expr {$y == $y1 && $x >= min($x1,$x2) && $x <= max($x1,$x2)}] }
    return 0
}

proc ::orcadai::is_auto_net {n} { return [regexp {^N\d+$} $n] }

# The net a pin is on now ("" = none).
proc ::orcadai::pin_net_now {page st ref n} {
    lassign [find_pin $page $ref $n $st] inst pin
    set cur [netname $pin $st]
    # 0.7.28: an unwired power pin (VSS, VDD ...) is on the net of its own name: free
    if {$cur ne "" && [string equal -nocase $cur [cstr $pin GetPinName]]} {
        lassign [pin_geom $pin $st] hx hy
        if {![llength [::eco::wires_at $page $st $hx $hy]]} { return "" }
    }
    return $cur
}

# Write the net name on a horizontal wire of the net the pin is already on.
# Only an automatically named net (N01234) gets a name; a pin on a named net
# is refused, because two names on one net short two nets.
proc ::orcadai::label_pin_net {ref pin net} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    set n [pin_number $page $ref $pin $st]
    set cur [pin_net_now $page $st $ref $n]
    if {$cur eq ""} { error "$ref.$n is not wired; use connect_pin_to_net (alias) to draw a stub with the name" }
    if {[string equal -nocase $cur $net]} { return "OK $ref.$n is already on '$net' (nothing drawn)" }
    if {![is_auto_net $cur]} { error "$ref.$n is on the named net '$cur'; writing '$net' there would join two nets. Rename with net_rename instead" }
    set need [alias_len $net]
    set best ""
    # 0.7.29: the free-room test also sees the texts of parts, net names and
    # symbols (as page.text_overlaps does), and a short net may have its name
    # run past the end of its wire when nothing is there.
    set items {}; set bodies {}; set pwires {}
    set textaware [expr {[info commands ::mate::hit_any] ne "" && [info commands ::mate::text_items] ne ""}]
    if {$textaware} {
        set items [::mate::text_items $page $st]
        set it [$page NewPartInstsIter $st]
        set inst [$it NextPartInst $st]
        while {$inst != "NULL"} { lappend bodies [concat [bbox_of $inst $st] [cstr $inst GetReference]]; set inst [$it NextPartInst $st] }
        catch {delete_DboPagePartInstsIter $it}
        set pwires [::mate::page_wires $page $st]
    }
    set tw [expr {7 * [string length $net] + 4}]
    foreach pass {0 1} {
        foreach w [page_wires $page $st] {
            lassign $w id x1 y1 x2 y2 wn
            if {$wn ne $cur || $y1 != $y2} continue
            set len [expr {abs($x2 - $x1)}]
            set lo [expr {min($x1,$x2)}]; set hi [expr {max($x1,$x2)}]
            if {$pass == 0 && $len < $need} continue
            if {$pass == 1 && $len < 20} continue
            set xmax [expr {$pass == 0 ? $hi - $need + 10 : $hi - 10}]
            for {set ax [expr {$lo + 10}]} {$ax <= $xmax} {incr ax 10} {
                if {$textaware} {
                    if {[::mate::hit_any [expr {$ax + 1}] [expr {$y1 - 11}] [expr {$ax + $tw - 1}] [expr {$y1 - 3}] $items $bodies $pwires "" -1]} continue
                } elseif {[occupied $page $st $ax [expr {$y1 - 14}] [expr {$ax + $need - 10}] [expr {$y1 - 2}]] ne ""} continue
                if {$best eq "" || $len > [lindex $best 1]} { set best [list $w $len $ax $y1] }
                break
            }
        }
        if {$best ne ""} break
    }
    if {$best eq ""} { error "no horizontal wire of net '$cur' has free room ([expr {$need / 100.0}] in) for the name '$net', even letting the name run past the end of a wire" }
    lassign $best w len ax ay
    page_check $page $ax $ay [expr {$ax + $need}] $ay "net name '$net'"
    UnSelectAll
    PlaceNetAlias [uu $page $ax] [uu $page $ay] $net
    UnSelectAll
    set got [pin_net_now $page $st $ref $n]
    if {![string equal -nocase $got $net]} {
        # take the name off again
        catch {
            set wire [stub_wire $page $st {*}[lrange $w 1 4]]
            set ait [$wire NewAliasesIter $st]
            set a [$ait NextAlias $st]
            while {$a != "NULL"} {
                if {[string equal -nocase [cstr $a GetName] $net]} { UnSelectAll; SelectObjectById [$a GetId $st]; Delete; UnSelectAll; break }
                set a [$ait NextAlias $st]
            }
            catch {delete_DboWireAliasesIter $ait}
        }
        error "VERIFY FAILED: after writing '$net' the pin is on '$got'; name removed again"
    }
    catch {$page MarkModified}
    return "OK $ref.$n: net '$cur' named '$net' on the wire ([join [lrange $w 1 4] ,]) at ($ax,$ay)"
}

# A straight stub from an unwired pin, outward, ending on the first wire it
# meets (T junction). The pin joins that wire's net. max: longest stub.
proc ::orcadai::join_pin_to_wire {ref pin {max 200}} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    if {![string is integer -strict $max] || $max < 10} { error "max must be an integer >= 10 (database units)" }
    set n [pin_number $page $ref $pin $st]
    lassign [find_pin $page $ref $n $st] inst p
    if {[pin_net_now $page $st $ref $n] ne ""} { error "$ref.$n is already on net '[netname $p $st]'" }
    lassign [pin_geom $p $st] hx hy dx dy
    set W [page_wires $page $st]
    set hit ""
    for {set d 10} {$d <= $max && $hit eq ""} {incr d 10} {
        set x [expr {$hx + $dx * $d}]
        set y [expr {$hy + $dy * $d}]
        foreach w $W {
            lassign $w id x1 y1 x2 y2 wn
            if {![on_seg $x $y $x1 $y1 $x2 $y2]} continue
            # running along the wire would join it over its length: refuse
            if {($dx != 0 && $y1 == $y2) || ($dy != 0 && $x1 == $x2)} { error "BLOCKED: the stub from $ref.$n would run along wire ($x1,$y1)-($x2,$y2)" }
            set hit [list $x $y $w]
            break
        }
    }
    if {$hit eq ""} { error "no wire within [expr {$max / 100.0}] in straight out of $ref.$n" }
    lassign $hit ex ey w
    lassign $w wid x1 y1 x2 y2 wn
    if {abs($ex - $hx) + abs($ey - $hy) > 10} {
        set blk [occupied $page $st [expr {$hx + $dx}] [expr {$hy + $dy}] [expr {$ex - $dx}] [expr {$ey - $dy}]]
        if {$blk ne ""} { error "BLOCKED: the stub ($hx,$hy)-($ex,$ey) would touch $blk" }
    }
    foreach q [all_pins $page $st] {
        if {[lindex $q 2] == $ex && [lindex $q 3] == $ey} { error "BLOCKED: a pin ([lindex $q 0]) sits where the stub meets the wire" }
    }
    set before [all_ids $page $st]
    UnSelectAll
    PlaceWire [uu $page $hx] [uu $page $hy] [uu $page $ex] [uu $page $ey]
    UnSelectAll
    # the wire's net after joining (an automatic name may have changed)
    set want ""
    foreach x [page_wires $page $st] { if {[lindex $x 0] == $wid} { set want [lindex $x 5] } }
    set got [pin_net_now $page $st $ref $n]
    if {$got eq "" || ![string equal -nocase $got $want]} {
        set k [rollback $page $st $before]
        error "VERIFY FAILED: $ref.$n ended on '$got', the wire is on '$want'; removed $k object(s)"
    }
    catch {$page MarkModified}
    return "OK $ref.$n joined wire ($x1,$y1)-($x2,$y2) at ($ex,$ey) with a [expr {abs($ex - $hx) + abs($ey - $hy)}] unit stub; net '$got' (was '$wn')"
}

# Delete the one wire running through (x,y), with the net names on it.
proc ::orcadai::wire_delete {x y} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    foreach v [list $x $y] { if {![string is integer -strict $v]} { error "x and y are database units (integers)" } }
    set hits {}
    foreach w [page_wires $page $st] {
        lassign $w id x1 y1 x2 y2 wn
        if {[on_seg $x $y $x1 $y1 $x2 $y2]} { lappend hits $w }
    }
    if {![llength $hits]} { error "no wire through ($x,$y)" }
    if {[llength $hits] > 1} {
        set l {}
        foreach w $hits { lappend l "([join [lrange $w 1 4] ,]) [lindex $w 5]" }
        error "[llength $hits] wires meet at ($x,$y): [join $l {; }]; give a point inside one of them"
    }
    lassign [lindex $hits 0] id x1 y1 x2 y2 wn
    UnSelectAll
    SelectObjectById $id
    Delete
    UnSelectAll
    foreach w [page_wires $page $st] { if {[lindex $w 0] == $id} { error "the wire ($x1,$y1)-($x2,$y2) is still there" } }
    catch {$page MarkModified}
    return "OK deleted wire ($x1,$y1)-($x2,$y2) of net '$wn'"
}
