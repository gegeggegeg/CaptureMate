# connect.tcl  -- OrCAD Capture 22.1
# Connects one pin on the active schematic page to a net, either with a short
# stub wire + net alias or with a stub wire + power/ground symbol, and then
# verifies the result from the design database.
#
# Requires read_page.tcl in the same folder (shared helpers).
#
# Usage (Capture Command Window, schematic page active):
#     source {<engine folder>/connect.tcl}
#     ::orcadai::allow_writes {*DESIGN3.DSN}          ;# writes are blocked until this is set
#     ::orcadai::connect_pin_alias U1 3 MY_NET
#     ::orcadai::connect_pin_power R5 2 ground {C:/Cadence/SPB_22.1/tools/capture/library/capsym.olb} GND GND
#
# A part is addressed by reference; if several parts share a reference (for
# example unannotated "R?") append its location in database units: "R?@600,200".
# All lengths and coordinates passed to these procs are database units
# (1/100 inch on an inch page).

source [file join [file dirname [info script]] read_page.tcl]
# page and library checks made before Capture is asked to draw (0.7.17)
source [file join [file dirname [info script]] DrawGuard.tcl]

namespace eval ::orcadai {
    # kept when this file is loaded again
    variable write_allow
    if {![info exists write_allow]} { set write_allow "" }
}

# ---------------------------------------------------------------- write guard

proc ::orcadai::design_path {page} {
    set c [DboTclHelper_sMakeCString]
    [[$page GetOwner] GetOwner] GetName $c
    return [DboTclHelper_sGetConstCharPtr $c]
}

# Patterns: the one given here plus one pattern per line in write_allow_extra.txt
# next to this file (e.g. the project's master design).
proc ::orcadai::allow_writes {pattern} {
    variable write_allow
    set write_allow [list $pattern]
    if {[info exists ::orcadai_home]} { set f [file join $::orcadai_home write_allow_extra.txt] } else { set f [file join [file dirname [file normalize [info script]]] write_allow_extra.txt] }
    if {[file exists $f]} {
        set h [open $f r]; fconfigure $h -encoding utf-8
        foreach l [split [read $h] \n] { set l [string trim $l]; if {$l ne "" && ![string match #* $l]} { lappend write_allow $l } }
        close $h
    }
    return "writes allowed only for designs matching: [join $write_allow { | }]"
}

# 1 if the design path matches one of the allowed patterns
proc ::orcadai::write_ok {p} {
    variable write_allow
    foreach pat $write_allow { if {[string match -nocase $pat $p]} { return 1 } }
    return 0
}

# Every proc that modifies the design calls this first.
proc ::orcadai::guard {page} {
    variable write_allow
    set p [design_path $page]
    if {![write_ok $p]} {
        error "WRITE BLOCKED: active design '$p' does not match allow pattern '[join $write_allow { | }]'"
    }
    expect_check $p
    return $p
}

# 0.7.29: the one design this session may change (sys.expect_design); while it
# is set, any other design that is active in Capture is refused even when the
# allow pattern lets it be written (the user may switch designs at any time)
proc ::orcadai::expect_check {p} {
    variable expect_design
    if {![info exists expect_design] || $expect_design eq ""} return
    set a [string tolower [file normalize $p]]
    set b [string tolower [file normalize $expect_design]]
    if {$a ne $b} { error "WRONG DESIGN: Capture's active design is '$p', this session works on '$expect_design' only; nothing changed. Make that design active in Capture (click its tab) and try again" }
}
proc ::orcadai::expect_design {{path ""}} {
    variable expect_design
    if {$path eq ""} { return "expected design: [expr {[info exists expect_design] && $expect_design ne "" ? $expect_design : "(none)"}]" }
    if {$path eq "off"} { set expect_design ""; return "expected design: none (only the allow pattern guards writes)" }
    set expect_design $path
    return "expected design: $path (any other active design is refused)"
}

# ------------------------------------------------------------------- helpers

# database units -> the units the Place* commands expect
proc ::orcadai::uu {page v} {
    return [format %.4f [expr {double($v) / [$page GetPhysicalGranularity]}]]
}

# Returns {inst pin} for ref/pin number on the page. Errors if missing or ambiguous.
proc ::orcadai::find_pin {page ref pinnum st} {
    set wantloc ""
    if {[regexp {^(.*)@(-?\d+),(-?\d+)$} $ref -> r x y]} {
        set ref $r
        set wantloc [list $x $y]
    }
    set found {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        if {[cstr $inst GetReference] eq $ref && ($wantloc eq "" || [pt $inst GetLocation $st] eq $wantloc)} {
            set pit [$inst NewPinsIter $st]
            set pin [$pit NextPin $st]
            while {$pin != "NULL"} {
                if {[cstr $pin GetPinNumber] eq $pinnum} { lappend found [list $inst $pin] }
                set pin [$pit NextPin $st]
            }
            catch {delete_DboPartInstPinsIter $pit}
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {[llength $found] == 0} { error "pin $ref.$pinnum not found on the active page" }
    if {[llength $found] > 1} { error "pin $ref.$pinnum is ambiguous ([llength $found] matches); address the part as ref@x,y" }
    return [lindex $found 0]
}

# Returns the part instance for a reference (optionally "ref@x,y").
proc ::orcadai::find_part {page ref st} {
    set wantloc ""
    if {[regexp {^(.*)@(-?\d+),(-?\d+)$} $ref -> r x y]} {
        set ref $r
        set wantloc [list $x $y]
    }
    set found {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        if {[cstr $inst GetReference] eq $ref && ($wantloc eq "" || [pt $inst GetLocation $st] eq $wantloc)} { lappend found $inst }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {[llength $found] == 0} { error "part $ref not found on the active page" }
    if {[llength $found] > 1} { error "part $ref is ambiguous ([llength $found] matches); address it as ref@x,y" }
    return [lindex $found 0]
}

# Returns {hx hy dx dy}: the pin's connection point and its outward direction.
proc ::orcadai::pin_geom {pin st} {
    lassign [pt $pin GetOffsetHotSpot $st] hx hy
    lassign [pt $pin GetOffsetStartPoint $st] sx sy
    set dx [expr {$hx > $sx ? 1 : ($hx < $sx ? -1 : 0)}]
    set dy [expr {$hy > $sy ? 1 : ($hy < $sy ? -1 : 0)}]
    if {$dx == 0 && $dy == 0} { error "cannot determine pin direction (zero-length pin)" }
    return [list $hx $hy $dx $dy]
}

# 1 if the bounding boxes of a and b share at least one point. Exact for
# axis-aligned segments, points and rectangles; conservative for diagonals.
proc ::orcadai::box_hit {ax1 ay1 ax2 ay2 bx1 by1 bx2 by2} {
    return [expr {min($ax1,$ax2) <= max($bx1,$bx2) && min($bx1,$bx2) <= max($ax1,$ax2) &&
                  min($ay1,$ay2) <= max($by1,$by2) && min($by1,$by2) <= max($ay1,$ay2)}]
}

proc ::orcadai::bbox_of {obj st} {
    set bb [$obj GetOffsetBoundingBox $st]
    set tl [DboTclHelper_sGetCRectTopLeft $bb]
    set br [DboTclHelper_sGetCRectBottomRight $bb]
    return [list [DboTclHelper_sGetCPointX $tl] [DboTclHelper_sGetCPointY $tl] [DboTclHelper_sGetCPointX $br] [DboTclHelper_sGetCPointY $br]]
}

# All power/ground symbols, off-page connectors and ports on the page as
# {kind name id {locx locy} {hotx hoty} {x1 y1 x2 y2}}.
proc ::orcadai::symbols {page st} {
    set out {}
    foreach {kind newc next del} {
        global  NewGlobalsIter           NextGlobal           delete_DboPageGlobalsIter
        offpage NewOffPageConnectorsIter NextOffPageConnector delete_DboPageOffPageConnectorsIter
        port    NewPortsIter             NextPort             delete_DboPagePortsIter
    } {
        if {$kind eq "offpage"} {
            set it [$page $newc $st $::IterDefs_ALL]
        } else {
            set it [$page $newc $st]
        }
        set o [$it $next $st]
        while {$o != "NULL"} {
            lappend out [list $kind [cstr $o GetName] [$o GetId $st] [pt $o GetLocation $st] [pt $o GetOffsetHotSpot $st] [bbox_of $o $st]]
            set o [$it $next $st]
        }
        catch {$del $it}
    }
    return $out
}

# Notes written on the page (comment text): {x1 y1 x2 y2 text} each, in page
# coordinates. Only objects of the comment-text type are cast: casting any
# other drawing to a comment text corrupts Capture's memory.
proc ::orcadai::comment_texts {page st} {
    set out {}
    catch {
        set it [$page NewCommentGraphicsIter $st]
        set g [$it NextCommentGraphic $st]
        while {$g != "NULL"} {
            if {[$g GetObjectType] == 61} {
                catch {
                    set ct [[DboGraphicInstanceToDboGraphicCommentTextInst $g] GetDboCommentText]
                    set b [$ct GetBoundingBox]
                    set tl [DboTclHelper_sGetCRectTopLeft $b]
                    set br [DboTclHelper_sGetCRectBottomRight $b]
                    set c [DboTclHelper_sMakeCString]
                    $ct GetText $c
                    lappend out [list [DboTclHelper_sGetCPointX $tl] [DboTclHelper_sGetCPointY $tl] [DboTclHelper_sGetCPointX $br] [DboTclHelper_sGetCPointY $br] [DboTclHelper_sGetConstCharPtr $c]]
                }
            }
            set g [$it NextCommentGraphic $st]
        }
        catch {delete_DboPageCommentGraphicsIter $it}
    }
    return $out
}

# Returns "" if the region (x1,y1)-(x2,y2) touches nothing, otherwise a
# description of the first thing it touches.
proc ::orcadai::occupied {page st x1 y1 x2 y2} {
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    set hit ""
    while {$w != "NULL" && $hit eq ""} {
        lassign [pt $w GetStartPoint $st] wx1 wy1
        lassign [pt $w GetEndPoint $st] wx2 wy2
        if {[box_hit $x1 $y1 $x2 $y2 $wx1 $wy1 $wx2 $wy2]} {
            set hit "wire ($wx1,$wy1)-($wx2,$wy2) on net '[cstr $w GetNetName]'"
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    if {$hit ne ""} { return $hit }

    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL" && $hit eq ""} {
        set ref [cstr $inst GetReference]
        lassign [bbox_of $inst $st] bx1 by1 bx2 by2
        if {[box_hit $x1 $y1 $x2 $y2 $bx1 $by1 $bx2 $by2]} {
            set hit "body of part $ref"
        } else {
            set pit [$inst NewPinsIter $st]
            set pin [$pit NextPin $st]
            while {$pin != "NULL" && $hit eq ""} {
                lassign [pt $pin GetOffsetHotSpot $st] px py
                lassign [pt $pin GetOffsetStartPoint $st] qx qy
                if {[box_hit $x1 $y1 $x2 $y2 $px $py $qx $qy]} {
                    set hit "pin $ref.[cstr $pin GetPinNumber]"
                }
                set pin [$pit NextPin $st]
            }
            catch {delete_DboPartInstPinsIter $pit}
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {$hit ne ""} { return $hit }

    foreach s [symbols $page $st] {
        lassign [lindex $s 5] bx1 by1 bx2 by2
        if {[box_hit $x1 $y1 $x2 $y2 $bx1 $by1 $bx2 $by2]} {
            return "[lindex $s 0] symbol '[lindex $s 1]' at ([join [lindex $s 3] ,])"
        }
    }
    foreach t [comment_texts $page $st] {
        lassign $t bx1 by1 bx2 by2 txt
        if {[box_hit $x1 $y1 $x2 $y2 [expr {$bx1 - 4}] [expr {$by1 - 4}] [expr {$bx2 + 4}] [expr {$by2 + 4}]]} {
            return "note '[string range $txt 0 40]'"
        }
    }
    return ""
}

# Common front half of both connect procs: find the pin, make sure it is
# unconnected, compute the stub and make sure the stub's path is free.
# Returns {hx hy ex ey dx dy}.
proc ::orcadai::plan_stub {page st ref pinnum len} {
    if {![string is integer -strict $len] || $len < 10} { error "stub length must be an integer >= 10 database units" }
    lassign [find_pin $page $ref $pinnum $st] inst pin
    set cur [netname $pin $st]
    lassign [pin_geom $pin $st] hx hy dx dy
    # 0.7.28: an unwired power pin (VSS, VDD ...) sits on the net of its own name
    if {[pin_net_now $page $st $ref $pinnum] ne ""} { error "pin $ref.$pinnum is already on net '$cur'" }
    # 0.7.29: a wire runs through the pin's end but Capture did not join them
    # (seen after a part was moved by the engine). A stub drawn from here would
    # join that wire's net to the new one (seen once: an enable pin nearly joined to GND).
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    set onw ""
    while {$w != "NULL" && $onw eq ""} {
        lassign [pt $w GetStartPoint $st] x1 y1
        lassign [pt $w GetEndPoint $st] x2 y2
        if {[on_seg $hx $hy $x1 $y1 $x2 $y2]} { set onw "($x1,$y1)-($x2,$y2) of net '[cstr $w GetNetName]'" }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    if {$onw ne ""} { error "REFUSED: $ref.$pinnum at ($hx,$hy) lies on the wire $onw but is not joined to it; a stub from here would join that net. Delete the wire and draw it again (or place the part again) first" }
    set ex [expr {$hx + $dx * $len}]
    set ey [expr {$hy + $dy * $len}]
    page_check $page $hx $hy $ex $ey "stub of $ref.$pinnum"
    # the first point of the stub is the pin itself, so test from one unit beyond it
    set blk [occupied $page $st [expr {$hx + $dx}] [expr {$hy + $dy}] $ex $ey]
    if {$blk ne ""} { error "BLOCKED: stub ($hx,$hy)-($ex,$ey) would touch $blk" }
    return [list $hx $hy $ex $ey $dx $dy]
}

proc ::orcadai::verify_pin_net {page st ref pinnum net} {
    lassign [find_pin $page $ref $pinnum $st] inst pin
    set got [netname $pin $st]
    if {![string equal -nocase $got $net]} {
        error "VERIFY FAILED: pin $ref.$pinnum is on net '$got', expected '$net'"
    }
    return $got
}

# ------------------------------------------------------------ public commands

# Length of a stub that is long enough to carry a net name written along it.
proc ::orcadai::alias_len {net} {
    set l [expr {int(ceil((6 * [string length $net] + 20) / 10.0)) * 10}]
    return [expr {$l < 30 ? 30 : $l}]
}

# The alias object called $net on the wire running between the two points.
proc ::orcadai::alias_on_stub {page st x1 y1 x2 y2 net} {
    set w [stub_wire $page $st $x1 $y1 $x2 $y2]
    set found ""
    set ait [$w NewAliasesIter $st]
    set a [$ait NextAlias $st]
    while {$a != "NULL"} {
        if {[string equal -nocase [cstr $a GetName] $net]} { set found $a }
        set a [$ait NextAlias $st]
    }
    catch {delete_DboWireAliasesIter $ait}
    if {$found eq ""} { error "net alias '$net' not found on stub ($x1,$y1)-($x2,$y2)" }
    return $found
}

# The wire object running between the two points (in either direction).
proc ::orcadai::stub_wire {page st x1 y1 x2 y2} {
    set found ""
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        set s [pt $w GetStartPoint $st]
        set e [pt $w GetEndPoint $st]
        if {($s eq [list $x1 $y1] && $e eq [list $x2 $y2]) || ($s eq [list $x2 $y2] && $e eq [list $x1 $y1])} { set found $w }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    if {$found eq ""} { error "no wire between ($x1,$y1) and ($x2,$y2)" }
    return $found
}

# Length of the drawn alias text along its wire, in database units; 0 if it
# cannot be measured.
proc ::orcadai::alias_text_len {a} {
    set t 0
    catch {
        set bb [$a GetBoundingBox]
        set tl [DboTclHelper_sGetCRectTopLeft $bb]
        set br [DboTclHelper_sGetCRectBottomRight $bb]
        set w [expr {abs([DboTclHelper_sGetCPointX $br] - [DboTclHelper_sGetCPointX $tl])}]
        set h [expr {abs([DboTclHelper_sGetCPointY $br] - [DboTclHelper_sGetCPointY $tl])}]
        set t [expr {max($w,$h)}]
    }
    if {$t < 0 || $t > 2000} { set t 0 }
    return $t
}

# Stub wire + net alias. The stub is made long enough for the name, and the
# name is written along it: on a vertical stub the alias is rotated so the
# text runs parallel to the wire. After placing, the real size of the text is
# measured; if it is longer than the stub allows, the stub is removed and
# drawn again at the measured length.
proc ::orcadai::connect_pin_alias {ref pinnum net {len 0} {retry 1}} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    # engineers write net names on horizontal wires (98%): a pin that points
    # up or down gets a short vertical leg and then a horizontal one
    lassign [find_pin $page $ref $pinnum $st] _i _p
    lassign [pin_geom $_p $st] _hx _hy _dx _dy
    if {$_dx == 0 && [info exists ::orcadai::style::P(alias_horizontal)] && $::orcadai::style::P(alias_horizontal)} {
        return [connect_pin_alias_l $ref $pinnum $net $len]
    }
    if {$len == 0} { set len [alias_len $net] }
    lassign [plan_stub $page $st $ref $pinnum $len] hx hy ex ey dx dy
    # anchor of the text: horizontal text runs to the right of its anchor,
    # rotated text runs upward from it, so the anchor sits at the left / lower
    # end of the stub and the text stays inside the stub's length
    if {$dx != 0} {
        # on a stub going right the name sits at its far end, clear of the
        # part's value text next to the pin
        set ax [expr {$dx > 0 ? $hx + max(10, $len - [alias_len $net] + 10) : $ex + 10}]
        set ay $hy
    } else {
        set ax $hx
        set ay [expr {$dy < 0 ? $hy - 10 : $ey - 10}]
    }
    UnSelectAll
    PlaceWire [uu $page $hx] [uu $page $hy] [uu $page $ex] [uu $page $ey]
    PlaceNetAlias [uu $page $ax] [uu $page $ay] $net
    UnSelectAll
    set rot 0
    if {$dx == 0} {
        set a [alias_on_stub $page $st $hx $hy $ex $ey $net]
        SelectObjectById [$a GetId $st]
        Rotate
        UnSelectAll
        set rot [[alias_on_stub $page $st $hx $hy $ex $ey $net] GetRotation $st]
    }
    # only trust the measurement if it is in a plausible range for this name
    set raw [alias_text_len [alias_on_stub $page $st $hx $hy $ex $ey $net]]
    set est [expr {6 * [string length $net]}]
    set tlen [expr {($raw >= $est * 0.4 && $raw <= $est * 3) ? $raw : 0}]
    if {$tlen + 20 > $len} {
        if {!$retry} { error "net name '$net' is $tlen units long and does not fit on a $len unit stub" }
        set wid [[stub_wire $page $st $hx $hy $ex $ey] GetId $st]
        UnSelectAll
        SelectObjectById $wid
        Delete
        UnSelectAll
        return [connect_pin_alias $ref $pinnum $net [expr {int(ceil(($tlen + 20) / 10.0)) * 10}] 0]
    }
    verify_pin_net $page $st $ref $pinnum $net
    return "OK $ref.$pinnum -> $net  stub ($hx,$hy)-($ex,$ey) length $len  alias at ($ax,$ay) rotation=$rot measured_text=$raw"
}

# Net name on an up/down pin: vertical leg of 0.2 in, then a horizontal leg to
# whichever side is free (right first), with the name on the horizontal leg.
proc ::orcadai::connect_pin_alias_l {ref pinnum net {len 0}} {
    set st [DboState]
    set page [GetActivePage]
    if {$len == 0} { set len [expr {[alias_len $net] + 10}] }
    # vertical leg of 0.2 in; when the neighbours' names already run there
    # (parts side by side), a longer leg puts this name on its own row
    set done ""
    set why ""
    foreach leg {20 40 60 80} {
        if {[catch {plan_stub $page $st $ref $pinnum $leg} r]} { set why $r; continue }
        lassign $r hx hy cx cy dx dy
        foreach side {1 -1} {
            set ex [expr {$cx + $side * $len}]
            if {[catch {page_check $page $cx $cy $ex $cy "net name '$net'"} why]} continue
            set blk [occupied $page $st [expr {min($cx,$ex) + ($side > 0 ? 1 : 0)}] [expr {$cy - 14}] [expr {max($cx,$ex) - ($side < 0 ? 1 : 0)}] [expr {$cy + 4}]]
            if {$blk eq ""} { set done $side; break }
            set why $blk
        }
        if {$done ne ""} break
    }
    if {$done eq ""} { error "BLOCKED: no room left or right of $ref.$pinnum for the net name '$net' with a 0.2 to 0.8 in leg ($why)" }
    set ex [expr {$cx + $done * $len}]
    set ax [expr {min($cx,$ex) + 10}]
    UnSelectAll
    PlaceWire [uu $page $hx] [uu $page $hy] [uu $page $cx] [uu $page $cy]
    UnSelectAll
    PlaceWire [uu $page $cx] [uu $page $cy] [uu $page $ex] [uu $page $cy]
    PlaceNetAlias [uu $page $ax] [uu $page $cy] $net
    UnSelectAll
    verify_pin_net $page $st $ref $pinnum $net
    return "OK $ref.$pinnum -> $net  stub ($hx,$hy)-($cx,$cy)-($ex,$cy)  alias at ($ax,$cy) rotation=0[expr {abs($cy - $hy) > 20 ? "  (leg [expr {abs($cy - $hy)}] to clear the neighbours)" : ""}]"
}

# Stub wire + power or ground symbol. The Place command positions a symbol by
# its origin, not by its connection point, so the symbol is placed once to
# measure that offset and, if needed, deleted and placed again so that its
# connection point lands exactly on the end of the stub.
proc ::orcadai::connect_pin_power {ref pinnum kind lib symbol name {len 20}} {
    if {$kind ni {power ground}} { error "kind must be power or ground" }
    set cmd [expr {$kind eq "power" ? "PlacePower" : "PlaceGround"}]
    set st [DboState]
    set page [GetActivePage]
    guard $page
    lassign [plan_stub $page $st $ref $pinnum $len] hx hy ex ey dx dy
    # 0.7.27: on a pin that points sideways the symbol does not sit on the end
    # of the horizontal stub (its bar would lie on the wire): the stub turns
    # down for ground / up for power and the symbol goes at the end of that leg.
    # 0.7.28: when the leg would cross the wires of neighbouring pins (a pin in
    # the middle of a row), the horizontal stub is made longer until it is clear
    set bx $ex; set by $ey
    if {$dy == 0} {
        set sgn [expr {$kind eq "ground" ? 1 : -1}]
        set leg ""
        for {set hl $len} {$hl <= 200 && $leg eq ""} {incr hl 20} {
            set tx [expr {$hx + $dx * $hl}]
            if {$hl > $len && [occupied $page $st [expr {$hx + $dx}] $hy $tx $hy] ne ""} break
            foreach v {20 30 40} {
                set ny [expr {$hy + $sgn * $v}]
                set y1 [expr {min($hy + $sgn * 5, $ny + $sgn * 15)}]
                set y2 [expr {max($hy + $sgn * 5, $ny + $sgn * 15)}]
                if {[occupied $page $st [expr {$tx - 12}] $y1 [expr {$tx + 12}] $y2] eq ""} { set leg $v; set ex $tx; break }
            }
        }
        if {$leg eq ""} { error "BLOCKED: no room for the $name symbol below/above a stub from $ref.$pinnum (tried stubs up to 2 in)" }
        set bx $ex
        set ey [expr {$hy + $sgn * $leg}]
    }
    # 0.7.28: a power symbol's name must not land on the name of another
    # symbol: the stub / leg is made longer (0.2 in at a time) until it is free
    if {$kind eq "power" && [info commands ::mate::text_items] ne ""} {
        set tw [expr {7 * [string length $name] + 6}]
        set syms {}
        foreach t [::mate::text_items $page $st] { if {[lindex $t 4] in {global offpage}} { lappend syms $t } }
        for {set k 0} {$k < 3} {incr k} {
            set hit 0
            foreach t $syms {
                lassign $t bx1 by1 bx2 by2
                if {$ex - $tw / 2 < $bx2 && $bx1 < $ex + $tw / 2 && $ey - 34 < $by2 && $by1 < $ey} { set hit 1 }
            }
            if {!$hit} break
            if {[occupied $page $st [expr {$ex - 12}] [expr {$ey - 36}] [expr {$ex + 12}] [expr {$ey - 1}]] ne ""} break
            set ey [expr {$ey - 20}]
        }
    }
    # the symbol itself must stay on the page too (Capture would otherwise
    # move it inside, away from the stub end)
    page_check $page [expr {$ex - 30}] [expr {$ey - 40}] [expr {$ex + 30}] [expr {$ey + 40}] "$name symbol on $ref.$pinnum"

    set before {}
    foreach s [symbols $page $st] { lappend before [lindex $s 2] }

    UnSelectAll
    PlaceWire [uu $page $hx] [uu $page $hy] [uu $page $bx] [uu $page $by]
    if {$by != $ey} {
        UnSelectAll
        PlaceWire [uu $page $bx] [uu $page $by] [uu $page $ex] [uu $page $ey]
    }
    place_power_symbol $page $st $kind $lib $symbol $name $ex $ey
    set new [new_symbol $page $st $before]
    lassign [lindex $new 3] lx ly
    lassign [lindex $new 4] sx sy
    # offset between the point asked for and where the connection point landed
    set ox [expr {$sx - $ex}]
    set oy [expr {$sy - $ey}]
    set replaced 0
    if {$sx != $ex || $sy != $ey} {
        UnSelectAll
        SelectObjectById [lindex $new 2]
        Delete
        UnSelectAll
        set left 0
        foreach s [symbols $page $st] { if {[lsearch -exact $before [lindex $s 2]] < 0} { incr left } }
        if {$left != 0} { error "could not remove the misplaced symbol (id [lindex $new 2]); page left with a stray '$name' at ($lx,$ly)" }
        place_power_symbol $page $st $kind $lib $symbol $name [expr {$ex - $ox}] [expr {$ey - $oy}]
        set new [new_symbol $page $st $before]
        lassign [lindex $new 4] sx sy
        set replaced 1
    }
    UnSelectAll
    if {$sx != $ex || $sy != $ey} { error "symbol connection point is at ($sx,$sy), expected ($ex,$ey)" }
    verify_pin_net $page $st $ref $pinnum $name
    return "OK $ref.$pinnum -> $name  stub ($hx,$hy)-[expr {$by != $ey ? "($bx,$by)-" : ""}]($ex,$ey)  symbol offset ($ox,$oy)  replaced=$replaced"
}

# Puts one power/ground symbol on the page at database coordinates (x,y).
# With lib "@copy" an existing symbol of the same name on this page is copied
# and pasted instead, which keeps the exact symbol the design already uses
# even when its original library is no longer reachable.
proc ::orcadai::place_power_symbol {page st kind lib symbol name x y} {
    UnSelectAll
    if {$lib eq "@copy"} {
        set src ""
        foreach s [symbols $page $st] {
            if {$src eq "" && [lindex $s 0] eq "global" && [lindex $s 1] eq $name} { set src [lindex $s 2] }
        }
        if {$src eq ""} { error "no existing '$name' symbol on this page to copy" }
        SelectObjectById $src
        Copy
        UnSelectAll
        Paste [uu $page $x] [uu $page $y]
    } elseif {$kind eq "power"} {
        PlacePower [uu $page $x] [uu $page $y] $lib $symbol $name
    } else {
        PlaceGround [uu $page $x] [uu $page $y] $lib $symbol $name
    }
    UnSelectAll
}

proc ::orcadai::new_symbol {page st before} {
    set new {}
    foreach s [symbols $page $st] {
        if {[lsearch -exact $before [lindex $s 2]] < 0} { lappend new $s }
    }
    if {[llength $new] != 1} { error "expected exactly 1 new symbol after placement, found [llength $new]" }
    return [lindex $new 0]
}

# Deletes objects by database id, one at a time.
proc ::orcadai::delete_ids {ids} {
    guard [GetActivePage]
    foreach id $ids {
        UnSelectAll
        SelectObjectById $id
        Delete
    }
    UnSelectAll
    return "deleted [llength $ids] object(s)"
}
