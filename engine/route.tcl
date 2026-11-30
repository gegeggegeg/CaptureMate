# route.tcl  -- OrCAD Capture 22.1
# Draws wires between pins like a person would: orthogonal, on the 0.1 inch
# grid, around parts, symbols and other pins. Also: generic part placement,
# new design creation and saving.
#
#   ::orcadai::route_pins  M1 D  M2 D           ;# one wire between two pins
#   ::orcadai::route_net   {M1.D M2.D M7.G} AN  ;# all pins of a net, optional label
#
# Electrical rules followed while routing (in Capture any of these would
# connect two nets):
#   - never run along an existing wire,
#   - never bend, start or end on an existing wire or pin,
#   - crossing a wire at right angles is allowed (crossings do not connect),
#     but costs extra.
# After drawing, which pins share a net is compared with before; any change
# other than joining the intended pins is rolled back.

source [file join [file dirname [info script]] template.tcl]

namespace eval ::orcadai {
    # the folder this engine was installed in: designs made with new_design
    # and the empty template live here
    variable home [file dirname [file normalize [info script]]]
}

namespace eval ::orcadai {
    variable G 10
}

# ------------------------------------------------------------ pin lookup

# Pin number from a pin number or pin name.
proc ::orcadai::pin_number {page ref pin st} {
    set inst [find_part $page $ref $st]
    set byname ""
    set nums {}
    set pit [$inst NewPinsIter $st]
    set p [$pit NextPin $st]
    while {$p != "NULL"} {
        set num [cstr $p GetPinNumber]
        lappend nums $num
        if {[string equal -nocase [cstr $p GetPinName] $pin]} { lappend byname $num }
        set p [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    if {[lsearch -exact $nums $pin] >= 0} { return $pin }
    if {[llength $byname] == 1} { return [lindex $byname 0] }
    if {[llength $byname] > 1} { error "pin name '$pin' of $ref is ambiguous; use the pin number" }
    error "$ref has no pin '$pin' (pins: [join $nums {, }])"
}

# "REF.PIN" -> {ref pin}; the last dot separates them.
proc ::orcadai::split_pin {s} {
    set i [string last . $s]
    if {$i <= 0} { error "pin '$s' must be written REF.PIN, e.g. M1.D" }
    return [list [string range $s 0 [expr {$i - 1}]] [string range $s [expr {$i + 1}] end]]
}

# Every pin on the page: list of {key net hx hy sx sy}
proc ::orcadai::all_pins {page st} {
    set out {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set ref [cstr $inst GetReference]
        lassign [pt $inst GetLocation $st] lx ly
        set pit [$inst NewPinsIter $st]
        set p [$pit NextPin $st]
        while {$p != "NULL"} {
            lassign [pt $p GetOffsetHotSpot $st] hx hy
            lassign [pt $p GetOffsetStartPoint $st] sx sy
            lappend out [list "$ref@$lx,$ly.[cstr $p GetPinNumber]" [netname $p $st] $hx $hy $sx $sy]
            set p [$pit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $pit}
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    return $out
}

# Which pins share a net, as a sorted list of sorted groups.
proc ::orcadai::pin_groups {pins {merge {}}} {
    set g [dict create]
    set n 0
    foreach p $pins {
        lassign $p key net
        if {$net eq ""} { set net "#single[incr n]" }
        dict lappend g $net $key
    }
    set groups [dict values $g]
    # join the groups that contain any of the keys in $merge
    if {[llength $merge]} {
        set joined {}
        set rest {}
        foreach grp $groups {
            set hit 0
            foreach k $merge { if {[lsearch -exact $grp $k] >= 0} { set hit 1 } }
            if {$hit} { set joined [concat $joined $grp] } else { lappend rest $grp }
        }
        set groups [concat $rest [list $joined]]
    }
    set out {}
    foreach grp $groups { lappend out [lsort $grp] }
    return [lsort $out]
}

# ------------------------------------------------------------ obstacle map

# Builds the cost map for routing inside window x1..x2, y1..y2.
#   hard($x,$y)  cannot be used at all
#   hw / vw      point lies inside a horizontal / vertical wire
#   soft         extra cost (text and label areas)
proc ::orcadai::route_map {page st x1 y1 x2 y2 free} {
    variable G
    upvar 1 hard hard hw hw vw vw soft soft
    array unset hard; array unset hw; array unset vw; array unset soft
    array set hard {}; array set hw {}; array set vw {}; array set soft {}
    set mark {{arr ax1 ay1 ax2 ay2} {
        upvar 1 $arr a
        set ax1 [expr {int(ceil($ax1 / 10.0)) * 10}]
        set ay1 [expr {int(ceil($ay1 / 10.0)) * 10}]
        for {set x $ax1} {$x <= $ax2} {incr x 10} {
            for {set y $ay1} {$y <= $ay2} {incr y 10} { set a($x,$y) 1 }
        }
    }}
    # wires
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        lassign [pt $w GetStartPoint $st] wx1 wy1
        lassign [pt $w GetEndPoint $st] wx2 wy2
        set hard($wx1,$wy1) 1
        set hard($wx2,$wy2) 1
        if {$wy1 == $wy2} {
            for {set x [expr {min($wx1,$wx2)}]} {$x <= max($wx1,$wx2)} {incr x $G} { set hw($x,$wy1) 1 }
        } elseif {$wx1 == $wx2} {
            for {set y [expr {min($wy1,$wy2)}]} {$y <= max($wy1,$wy2)} {incr y $G} { set vw($wx1,$y) 1 }
        }
        # net alias text along the wire
        if {![catch {set ait [$w NewAliasesIter $st]}]} {
            set a [$ait NextAlias $st]
            while {$a != "NULL"} {
                lassign [pt $a GetLocation $st] ax ay
                set tl [expr {6 * [string length [cstr $a GetName]] + 4}]
                if {[$a GetRotation $st] % 2} {
                    apply $mark soft [expr {$ax - 14}] [expr {$ay - $tl}] [expr {$ax - 1}] $ay
                } else {
                    apply $mark soft $ax [expr {$ay - 14}] [expr {$ax + $tl}] [expr {$ay - 1}]
                }
                set a [$ait NextAlias $st]
            }
            catch {delete_DboWireAliasesIter $ait}
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    # parts: body hard, label area soft
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        lassign [bbox_of $inst $st] bx1 by1 bx2 by2
        apply $mark hard $bx1 $by1 $bx2 $by2
        apply $mark soft [expr {$bx1 - 50}] [expr {$by1 - 20}] [expr {$bx2 + 60}] [expr {$by2 + 20}]
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    # pins: hard along the pin line, except the pins being routed
    foreach p [all_pins $page $st] {
        lassign $p key net hx hy sx sy
        if {[lsearch -exact $free "$hx,$hy"] >= 0} { unset -nocomplain hard($hx,$hy); continue }
        if {$hx == $sx} {
            for {set y [expr {min($hy,$sy)}]} {$y <= max($hy,$sy)} {incr y $G} { set hard($hx,$y) 1 }
        } else {
            for {set x [expr {min($hx,$sx)}]} {$x <= max($hx,$sx)} {incr x $G} { set hard($x,$hy) 1 }
        }
        # keep one grid step in front of a foreign pin free, so its own wire can leave it
        set fx [expr {$hx + ($hx - $sx == 0 ? 0 : ($hx > $sx ? $G : -$G))}]
        set fy [expr {$hy + ($hy - $sy == 0 ? 0 : ($hy > $sy ? $G : -$G))}]
        set hard($fx,$fy) 1
    }
    # power / ground / off-page / port symbols and their names
    foreach s [symbols $page $st] {
        lassign [lindex $s 5] bx1 by1 bx2 by2
        apply $mark hard $bx1 $by1 $bx2 $by2
        set tw [expr {6 * [string length [lindex $s 1]] + 10}]
        apply $mark soft [expr {$bx1 - $tw}] [expr {$by1 - 12}] [expr {$bx2 + $tw}] [expr {$by2 + 12}]
    }
    foreach k [lsort [array names hard]] { unset -nocomplain soft($k) }
}

# ------------------------------------------------------------ search

# A* from pin hotspot (sx,sy) leaving in direction (sdx,sdy) to either a pin
# hotspot reached in direction (gdx,gdy) [goal kind "pin"] or any point of
# $targets {x,y orientation} reached at right angles [goal kind "wire"].
# Returns the list of points of the path.
proc ::orcadai::astar {x1 y1 x2 y2 sx sy sdx sdy goal} {
    variable G
    upvar 1 hard hard hw hw vw vw soft soft
    set dirs {{10 0} {0 10} {-10 0} {0 -10}}
    set bend 6
    set cross 4
    set softc 2
    lassign $goal gkind
    if {$gkind eq "pin"} {
        lassign $goal - gx gy gdx gdy
        set hx $gx; set hy $gy
    } else {
        lassign $goal - targets
        array set tgt {}
        foreach t $targets { lassign $t k o; set tgt($k) $o }
        set hx [lindex [split [lindex $targets 0 0] ,] 0]
        set hy [lindex [split [lindex $targets 0 0] ,] 1]
    }
    set sdir [lsearch -exact $dirs [list $sdx $sdy]]
    if {$sdir < 0} { error "bad start direction" }
    # first step is forced: out of the pin
    set fx [expr {$sx + $sdx}]
    set fy [expr {$sy + $sdy}]
    if {[info exists hard($fx,$fy)]} { error "the pin is blocked right at its end" }
    array set best {}
    array set parent {}
    array set bucket {}
    set start "$fx,$fy,$sdir"
    set best($start) 1
    set parent($start) "$sx,$sy,-1"
    set h0 [expr {(abs($fx - $hx) + abs($fy - $hy)) / $G}]
    lappend bucket([expr {1 + $h0}]) $start
    set f [expr {1 + $h0}]
    set fmax [expr {$f + 4000}]
    set found ""
    set expanded 0
    while {$f <= $fmax && $found eq ""} {
        if {![info exists bucket($f)] || [llength $bucket($f)] == 0} { incr f; continue }
        set state [lindex $bucket($f) end]
        set bucket($f) [lrange $bucket($f) 0 end-1]
        lassign [split $state ,] x y d
        set g $best($state)
        if {[expr {$g + (abs($x - $hx) + abs($y - $hy)) / $G}] != $f} continue
        if {[incr expanded] > 60000} break
        set onw [expr {[info exists hw($x,$y)] || [info exists vw($x,$y)]}]
        for {set nd 0} {$nd < 4} {incr nd} {
            if {($nd + 2) % 4 == $d} continue
            # no bends on top of a wire
            if {$nd != $d && $onw} continue
            lassign [lindex $dirs $nd] dx dy
            set nx [expr {$x + $dx}]
            set ny [expr {$y + $dy}]
            if {$nx < $x1 || $nx > $x2 || $ny < $y1 || $ny > $y2} continue
            # goal tests
            if {$gkind eq "pin" && $nx == $gx && $ny == $gy} {
                if {$dx == -$gdx && $dy == -$gdy} {
                    set parent($nx,$ny,$nd) $state
                    set found "$nx,$ny,$nd"
                    break
                }
                continue
            }
            if {$gkind eq "wire" && [info exists tgt($nx,$ny)]} {
                set o $tgt($nx,$ny)
                # e: an end or corner of the net's wires, joined from any free side (0.7.26)
                if {$o eq "e" || ($o eq "h" && $dx == 0) || ($o eq "v" && $dy == 0)} {
                    set parent($nx,$ny,$nd) $state
                    set found "$nx,$ny,$nd"
                    break
                }
                continue
            }
            if {[info exists hard($nx,$ny)]} continue
            # never run along a wire
            if {$dy == 0 && [info exists hw($nx,$ny)]} continue
            if {$dx == 0 && [info exists vw($nx,$ny)]} continue
            set c 1
            if {$nd != $d} { incr c $bend }
            if {[info exists hw($nx,$ny)] || [info exists vw($nx,$ny)]} { incr c $cross }
            if {[info exists soft($nx,$ny)]} { incr c $softc }
            set ns "$nx,$ny,$nd"
            set ng [expr {$g + $c}]
            if {[info exists best($ns)] && $best($ns) <= $ng} continue
            set best($ns) $ng
            set parent($ns) $state
            set nf [expr {$ng + (abs($nx - $hx) + abs($ny - $hy)) / $G}]
            lappend bucket($nf) $ns
            if {$nf < $f} { set f $nf }
        }
    }
    if {$found eq ""} { error "NO ROUTE: no path found ($expanded points searched)" }
    set pts {}
    set s $found
    while 1 {
        lassign [split $s ,] x y d
        set pts [linsert $pts 0 [list $x $y]]
        if {$d == -1} break
        set s $parent($s)
    }
    return $pts
}

# Points -> segments, merging straight runs.
proc ::orcadai::segments {pts} {
    set segs {}
    set a [lindex $pts 0]
    set prev $a
    set pdx ""
    foreach p [lrange $pts 1 end] {
        set dx [expr {[lindex $p 0] - [lindex $prev 0]}]
        set dy [expr {[lindex $p 1] - [lindex $prev 1]}]
        set dir "[sign $dx],[sign $dy]"
        if {$pdx ne "" && $dir ne $pdx} {
            lappend segs [concat $a $prev]
            set a $prev
        }
        set pdx $dir
        set prev $p
    }
    lappend segs [concat $a $prev]
    return $segs
}

proc ::orcadai::sign {v} { return [expr {$v > 0 ? 1 : ($v < 0 ? -1 : 0)}] }

proc ::orcadai::window {page coords} {
    lassign [page_size $page] W H
    set xs {}; set ys {}
    foreach {x y} $coords { lappend xs $x; lappend ys $y }
    set m 250
    set x1 [expr {max(10, int([tcl::mathfunc::min {*}$xs] - $m) / 10 * 10)}]
    set y1 [expr {max(10, int([tcl::mathfunc::min {*}$ys] - $m) / 10 * 10)}]
    set x2 [expr {min($W - 10, int([tcl::mathfunc::max {*}$xs] + $m) / 10 * 10)}]
    set y2 [expr {min($H - 10, int([tcl::mathfunc::max {*}$ys] + $m) / 10 * 10)}]
    return [list $x1 $y1 $x2 $y2]
}

proc ::orcadai::draw_segments {page segs} {
    UnSelectAll
    foreach s $segs {
        lassign $s ax ay bx by
        PlaceWire [uu $page $ax] [uu $page $ay] [uu $page $bx] [uu $page $by]
        UnSelectAll
    }
}

# ------------------------------------------------------------ public

# One wire between two pins. Returns the drawn segments.
proc ::orcadai::route_pins {ref1 pin1 ref2 pin2} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    set n1 [pin_number $page $ref1 $pin1 $st]
    set n2 [pin_number $page $ref2 $pin2 $st]
    lassign [find_pin $page $ref1 $n1 $st] i1 p1
    lassign [find_pin $page $ref2 $n2 $st] i2 p2
    lassign [pin_geom $p1 $st] ax ay adx ady
    lassign [pin_geom $p2 $st] bx by bdx bdy
    foreach v [list $ax $ay $bx $by] { if {$v % 10} { error "pin is off the 0.1 inch grid; cannot route" } }
    set pins [all_pins $page $st]
    set k1 [lindex [lsearch -exact -inline -index 2 -all [lsearch -exact -inline -index 3 -all $pins $ay] $ax] 0 0]
    set k2 [lindex [lsearch -exact -inline -index 2 -all [lsearch -exact -inline -index 3 -all $pins $by] $bx] 0 0]
    set expect [pin_groups $pins [list $k1 $k2]]
    lassign [window $page [list $ax $ay $bx $by]] x1 y1 x2 y2
    route_map $page $st $x1 $y1 $x2 $y2 [list "$ax,$ay" "$bx,$by"]
    set pts [astar $x1 $y1 $x2 $y2 $ax $ay [expr {$adx * 10}] [expr {$ady * 10}] [list pin $bx $by [expr {$bdx * 10}] [expr {$bdy * 10}]]]
    set segs [segments $pts]
    set before [all_ids $page $st]
    draw_segments $page $segs
    set got [pin_groups [all_pins $page $st]]
    if {$got ne $expect} {
        set n [rollback $page $st $before]
        error "VERIFY FAILED: the wire changed other connections; removed $n object(s) again"
    }
    return $segs
}

# Connects all pins of one net with wires: the first two pin to pin, every
# further pin to the nearest point of the wires already drawn (a T junction).
# pins: list of REF.PIN; label: optional net name placed on the wire.
proc ::orcadai::route_net {pins {label ""}} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    if {[llength $pins] < 2} { error "a net needs at least two pins" }
    set before [all_ids $page $st]
    set mine {}
    if {[catch {
        lassign [split_pin [lindex $pins 0]] r1 q1
        lassign [split_pin [lindex $pins 1]] r2 q2
        set mine [route_pins $r1 $q1 $r2 $q2]
        foreach p [lrange $pins 2 end] {
            lassign [split_pin $p] r q
            set mine [concat $mine [route_to_net $r $q $mine]]
        }
        if {$label ne ""} { label_net $mine $label }
    } msg]} {
        set n [rollback $page $st $before]
        error "$msg -- removed $n object(s) again"
    }
    return "OK routed [llength $pins] pins with [llength $mine] wire segment(s)[expr {$label ne {} ? " labelled $label" : ""}]"
}

# Wire from a pin to the nearest interior point of the given segments.
proc ::orcadai::route_to_net {ref pin segs} {
    variable G
    set st [DboState]
    set page [GetActivePage]
    set n [pin_number $page $ref $pin $st]
    lassign [find_pin $page $ref $n $st] inst p
    lassign [pin_geom $p $st] ax ay adx ady
    set targets {}
    set coords [list $ax $ay]
    foreach s $segs {
        lassign $s sx1 sy1 sx2 sy2
        lappend coords $sx1 $sy1 $sx2 $sy2
        if {$sy1 == $sy2} {
            for {set x [expr {min($sx1,$sx2) + $G}]} {$x < max($sx1,$sx2)} {incr x $G} { lappend targets [list "$x,$sy1" h] }
        } else {
            for {set y [expr {min($sy1,$sy2) + $G}]} {$y < max($sy1,$sy2)} {incr y $G} { lappend targets [list "$sx1,$y" v] }
        }
    }
    set pins [all_pins $page $st]
    # 0.7.26: the ends and corners of the net's wires are targets too, so a pin can
    # join a corner or carry a wire on straight instead of coming back onto the
    # middle of a segment from the far side (detours like up-over-down). Not a pin
    # end (that pin's own stub), and not a point where three wires already meet.
    set ends {}
    foreach s $segs { lassign $s sx1 sy1 sx2 sy2; lappend ends "$sx1,$sy1" "$sx2,$sy2" }
    foreach e [lsort -unique $ends] {
        lassign [split $e ,] tx ty
        if {[lsearch -exact -index 2 [lsearch -exact -inline -all -index 3 $pins $ty] $tx] >= 0} continue
        if {[llength [::eco::wires_at $page $st $tx $ty]] >= 3} continue
        lappend targets [list $e e]
    }
    if {[llength $targets] == 0} { error "no wire point to join for $ref.$pin" }
    set k [lindex [lsearch -exact -inline -index 2 -all [lsearch -exact -inline -index 3 -all $pins $ay] $ax] 0 0]
    # the net of the existing wires is the net of their first end
    lassign [lindex $segs 0] ex ey
    set kn [lindex [lsearch -exact -inline -index 2 -all [lsearch -exact -inline -index 3 -all $pins $ey] $ex] 0 0]
    set expect [pin_groups $pins [list $k $kn]]
    lassign [window $page $coords] x1 y1 x2 y2
    route_map $page $st $x1 $y1 $x2 $y2 [list "$ax,$ay"]
    foreach t $targets {
        lassign [split [lindex $t 0] ,] tx ty
        unset -nocomplain hard($tx,$ty)
    }
    set pts [astar $x1 $y1 $x2 $y2 $ax $ay [expr {$adx * 10}] [expr {$ady * 10}] [list wire $targets]]
    set segs2 [segments $pts]
    set before [all_ids $page $st]
    draw_segments $page $segs2
    lassign [lindex $pts end] jx jy
    catch {PlaceJunction [uu $page $jx] [uu $page $jy]}
    UnSelectAll
    set got [pin_groups [all_pins $page $st]]
    if {$got ne $expect} {
        rollback $page $st $before
        error "VERIFY FAILED joining $ref.$pin: the wire changed other connections"
    }
    return $segs2
}

# Net name on the longest horizontal segment (or the longest one), written along it.
proc ::orcadai::label_net {segs name} {
    # 0.7.28: the first place on a horizontal wire of the net where the name
    # is clear of other texts, part bodies and wires
    if {[info commands ::mate::text_items] ne ""} {
        set page [GetActivePage]
        set st [DboState]
        set items [::mate::text_items $page $st]
        set bodies {}
        set it [$page NewPartInstsIter $st]
        set inst [$it NextPartInst $st]
        while {$inst != "NULL"} { lappend bodies [concat [bbox_of $inst $st] [cstr $inst GetReference]]; set inst [$it NextPartInst $st] }
        catch {delete_DboPagePartInstsIter $it}
        set wires [::mate::page_wires $page $st]
        set w [expr {7 * [string length $name] + 4}]
        set hs {}
        foreach s $segs { lassign $s ax ay bx by; if {$ay == $by} { lappend hs [list [expr {abs($bx - $ax)}] [expr {min($ax,$bx)}] [expr {max($ax,$bx)}] $ay] } }
        foreach h [lsort -decreasing -integer -index 0 $hs] {
            lassign $h l x1 x2 y
            for {set x [expr {$x1 + 10}]} {$x + $w <= $x2} {incr x 10} {
                if {![::mate::hit_any [expr {$x + 1}] [expr {$y - 11}] [expr {$x + $w - 1}] [expr {$y - 3}] $items $bodies $wires "" -1]} {
                    PlaceNetAlias [uu $page $x] [uu $page $y] $name
                    UnSelectAll
                    return
                }
            }
        }
    }
    set best ""
    set bl -1
    foreach s $segs {
        lassign $s ax ay bx by
        set l [expr {abs($bx - $ax) + abs($by - $ay)}]
        if {$ay == $by} { incr l 1000 }
        if {$l > $bl} { set bl $l; set best $s }
    }
    lassign $best ax ay bx by
    set page [GetActivePage]
    set st [DboState]
    if {$ay == $by} {
        set x [expr {min($ax,$bx) + 10}]
        PlaceNetAlias [uu $page $x] [uu $page $ay] $name
        UnSelectAll
    } else {
        set y [expr {max($ay,$by) - 10}]
        PlaceNetAlias [uu $page $ax] [uu $page $y] $name
        UnSelectAll
        catch {
            set a [alias_on_stub $page $st $ax $ay $bx $by $name]
            SelectObjectById [$a GetId $st]
            Rotate
            UnSelectAll
        }
    }
}

# ------------------------------------------------------------ parts, designs

# Places any library part; rot = number of 90 degree turns, mirror = 1 to flip
# top/bottom. Returns {ref {{number name hx hy} ...}}.
proc ::orcadai::mirror_mode {m} {
    set m [string tolower [string trim $m]]
    if {$m in {"" 0 false no none}} { return "" }
    if {$m in {1 true yes v}} { return "v" }
    if {$m in {h hv vh}} { return $m }
    error "mirror is 0, 1 / v (top-bottom), h (left-right) or hv, got '$m'"
}

proc ::orcadai::place_any {lib part x y {rot 0} {mirror 0} {ref ""}} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    set id [place_part $page $st $lib $part $x $y $rot]
    # 0.7.28: mirror 1 / v = top-bottom (as before), h = left-right, hv = both
    set m [::orcadai::mirror_mode $mirror]
    foreach c [split $m ""] {
        UnSelectAll
        SelectObjectById $id
        if {$c eq "v"} { MirrorVertical } else { MirrorHorizontal }
        UnSelectAll
    }
    set inst [inst_by_id $page $st $id]
    set cur [cstr $inst GetReference]
    if {$ref eq "" && [regexp {^([A-Za-z_]+)\?$} $cur -> pfx]} { set ref [next_reference $page $pfx] }
    if {$ref ne ""} {
        set_prop $inst "Part Reference" $ref
        set inst [inst_by_id $page $st $id]
    }
    set_prop $inst ORCADAI_PLACED 1
    set inst [inst_by_id $page $st $id]
    set pins {}
    set pit [$inst NewPinsIter $st]
    set p [$pit NextPin $st]
    while {$p != "NULL"} {
        lassign [pt $p GetOffsetHotSpot $st] hx hy
        lappend pins [list [cstr $p GetPinNumber] [cstr $p GetPinName] $hx $hy]
        set p [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    return [list [cstr $inst GetReference] [bbox_of $inst $st] $pins]
}

# Short wire + net name, power symbol or ground symbol on one pin.
# kind: alias | power | ground. A power/ground symbol already on the page with
# that name is copied; otherwise capsym.olb VCC_BAR / GND is used.
#
# 0.7.17: a pin already on that net is left alone; a pin already wired to an
# automatically named net gets the name written on its wire (kind alias); on
# any failure everything this call drew is removed again.
proc ::orcadai::connect_to_net {ref pin net kind} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    if {$kind ni {alias power ground}} { error "kind must be alias, power or ground" }
    set n [pin_number $page $ref $pin $st]
    set cur [pin_net_now $page $st $ref $n]
    if {$cur ne ""} {
        if {[string equal -nocase $cur $net]} { return "OK $ref.$n is already on '$net' (nothing drawn)" }
        if {$kind eq "alias"} { return [label_pin_net $ref $n $net] }
        error "pin $ref.$n is already on net '$cur'; to name that net '$net' use kind alias (writes the name on its wire), or join it to a wire of '$net' with eco.join_wire"
    }
    set before [all_ids $page $st]
    if {[catch {connect_to_net_draw $ref $n $net $kind} res]} {
        set k [rollback $page $st $before]
        error "$res[expr {$k ? " (removed the $k object(s) drawn before the failure)" : ""}]"
    }
    return $res
}

proc ::orcadai::connect_to_net_draw {ref n net kind} {
    set capsym {C:/Cadence/SPB_22.1/tools/capture/library/capsym.olb}
    switch -- $kind {
        alias  { return [connect_pin_alias $ref $n $net] }
        power  {
            if {[has_power_symbol $net]} { return [connect_pin_power $ref $n power @copy "" $net 20] }
            return [connect_pin_power $ref $n power $capsym VCC_BAR $net 20]
        }
        ground {
            if {[has_power_symbol $net]} { return [connect_pin_power $ref $n ground @copy "" $net 20] }
            # 0.7.26: a ground other than GND (SIO_AGND, GND_AUDIO ...) gets a symbol of
            # its own shape, so it does not look like GND on the page
            set cell GND
            if {[info commands ::mate::ground_cell] ne ""} { set cell [::mate::ground_cell $net] }
            return [connect_pin_power $ref $n ground $capsym $cell $net 20]
        }
        default { error "kind must be alias, power or ground" }
    }
}

# New design <engine folder>/<name>/<name>.DSN with one empty A-size page, opened
# in Capture. The DSN is a copy of an empty template (<engine folder>/_template/EMPTY.DSN).
# The template is made once through the database API; a design made that way
# stays held by Capture's session, which is why it is not opened directly.
proc ::orcadai::empty_template {} {
    variable home
    set tpl [file join $home _template EMPTY.DSN]
    if {[file exists $tpl]} { return $tpl }
    file mkdir [file dirname $tpl]
    set st [DboState]
    set sess $::DboSession_s_pDboSession
    set d [DboSession_CreateDesign $sess $st [DboTclHelper_sMakeCString EMPTY] [DboTclHelper_sMakeCString SCHEMATIC1]]
    if {$d eq "NULL" || $d eq ""} { error "Capture could not create the template design" }
    set sch ""
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    if {$v != "NULL"} { set sch [DboViewToDboSchematic $v] }
    catch {delete_DboLibViewsIter $sit}
    if {$sch eq ""} { set sch [$d NewSchematic [DboTclHelper_sMakeCString SCHEMATIC1] $st] }
    set pg [$sch NewPage $st [DboTclHelper_sMakeCString PAGE1]]
    # a page made through the API has no size: Capture's A size, 0.1 in grid (units 1/1000 in)
    $pg SetPageSizeInfo 9700 7200 100 0
    DboSession_MarkAllLibForSave $sess $d
    DboSession_SaveDesignAs $sess $d [DboTclHelper_sMakeCString [file nativename $tpl]]
    catch {DboSession_RemoveDesign $sess $d}
    if {![file exists $tpl]} { error "template design was not written" }
    return $tpl
}

proc ::orcadai::new_design {name} {
    variable write_allow
    variable home
    if {![regexp {^[A-Za-z0-9_-]{1,40}$} $name]} { error "design name may use letters, digits, _ and - only" }
    set dir [file join $home $name]
    set dsn [file nativename [file join $dir $name.DSN]]
    if {![write_ok $dsn]} { error "WRITE BLOCKED: $dsn is outside the allowed area '[join $write_allow { | }]'" }
    if {[file exists $dir]} { error "$dir already exists" }
    set tpl [empty_template]
    file mkdir $dir
    file copy $tpl $dsn
    set f [open [file join $dir $name.opj] w]
    puts $f "(ExpressProject \"$name\"
  (ProjectVersion \"19981106\")
  (ProjectType \"PCB\")
  (Folder \"Design Resources\"
    (Folder \"Library\")
    (\"Allegro Netlist Directory\" \"allegro\")
    (NoModify)
    (File \".\\$name.DSN\"
      (Type \"Schematic Design\"))
    (BuildFileAddedOrDeleted \"x\")
    (CompileFileAddedOrDeleted \"x\"))
  (Folder \"Layout\")
  (Folder \"Outputs\")
  (Folder \"Referenced Projects\")
  (Folder \"Logs\"))"
    close $f
    Open [file nativename [file join $dir $name.opj]]
    OPage SCHEMATIC1 PAGE1
    set page [GetActivePage]
    set got [design_path $page]
    if {![string equal -nocase [file normalize $got] [file normalize $dsn]]} { error "created $dsn but the active page belongs to '$got'" }
    lassign [page_size $page] W H
    if {$W < 300 || $H < 300} { error "created $dsn but its page size is wrong ($W x $H)" }
    return "created and opened $dsn (page [expr {$W/100.0}] x [expr {$H/100.0}] in)"
}

# Saves the design of the active page (only inside the allowed area).
proc ::orcadai::save_design {} {
    set page [GetActivePage]
    set path [guard $page]
    set d [DboLibToDboDesign [[$page GetOwner] GetOwner]]
    # SaveDesign only writes views marked for save: mark every page and
    # schematic, so edits on any page (not only ones Capture saw) are written.
    set st [DboState]
    catch {
        set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
        set v [$sit NextView $st]
        while {$v != "NULL"} {
            set sch [DboViewToDboSchematic $v]
            set pit [$sch NewPagesIter $st]
            set pg [$pit NextPage $st]
            while {$pg != "NULL"} { catch {$pg MarkModified}; set pg [$pit NextPage $st] }
            catch {$sch MarkModified}
            set v [$sit NextView $st]
        }
    }
    catch {$d MarkModified}
    DboSession_MarkAllLibForSave $::DboSession_s_pDboSession $d
    set r [DboSession_SaveDesign $::DboSession_s_pDboSession $d]
    if {![$r OK]} { error "Capture reported an error while saving $path" }
    return "saved $path"
}
