# template.tcl  -- OrCAD Capture 22.1
# Places a two-pin part (resistor, capacitor) in free space near a target pin
# and connects both ends, as one all-or-nothing operation.
#
# Requires connect.tcl and read_page.tcl in the same folder.
#
# Usage (Capture Command Window, schematic page active, writes allowed):
#     source {<engine folder>/template.tcl}
#     ::orcadai::allow_writes {*DESIGN3.DSN}
#     ::orcadai::add_pullup   U1 3 $lib R 10k $capsym VCC +3V3 MY_NET
#     ::orcadai::add_pulldown U1 4 $lib R 10k $capsym GND GND  MY_NET
#
# How it connects: the new part's signal end gets a short stub with the same
# net alias as the target pin, so no wire is routed between them. If the
# target pin is unconnected it gets a stub + alias too (the net name is then
# required). If anything fails, every object created so far is deleted again.
#
# Limits of this version: part text labels and drawn graphics/comments are not
# treated as obstacles (part bodies are padded instead); the part must have
# exactly two pins.

source [file join [file dirname [info script]] connect.tcl]

namespace eval ::orcadai {
    variable geom
    array set geom {}
}

# ------------------------------------------------------------ page snapshot

# Box of an object INCLUDING its displayed text (reference, value, net or
# symbol name), from GetBoundingBox; {} when it cannot be read or is empty.
proc ::orcadai::full_box {obj} {
    if {[catch {
        set r [$obj GetBoundingBox]
        set tl [DboTclHelper_sGetCRectTopLeft $r]
        set br [DboTclHelper_sGetCRectBottomRight $r]
        set b [list [DboTclHelper_sGetCPointX $tl] [DboTclHelper_sGetCPointY $tl] [DboTclHelper_sGetCPointX $br] [DboTclHelper_sGetCPointY $br]]
    }]} { return {} }
    lassign $b x1 y1 x2 y2
    if {$x1 == $x2 && $y1 == $y2} { return {} }
    return $b
}

proc ::orcadai::obox {x1 y1 x2 y2 desc} {
    return [list [expr {min($x1,$x2)}] [expr {min($y1,$y2)}] [expr {max($x1,$x2)}] [expr {max($y1,$y2)}] $desc]
}

# Everything on the page that new objects must keep clear of, as
# {x1 y1 x2 y2 description} with x1<=x2 and y1<=y2.
proc ::orcadai::obstacles {page st} {
    set obs {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        lassign [pt $w GetStartPoint $st] x1 y1
        lassign [pt $w GetEndPoint $st] x2 y2
        lappend obs [obox $x1 $y1 $x2 $y2 "wire on net '[cstr $w GetNetName]'"]
        if {![catch {set ait [$w NewAliasesIter $st]}]} {
            set a [$ait NextAlias $st]
            while {$a != "NULL"} {
                set nm [cstr $a GetName]
                set fb [full_box $a]
                if {[llength $fb] == 4} {
                    lassign $fb fx1 fy1 fx2 fy2
                    lappend obs [obox [expr {$fx1 - 2}] [expr {$fy1 - 2}] [expr {$fx2 + 2}] [expr {$fy2 + 2}] "net alias '$nm'"]
                    set a [$ait NextAlias $st]
                    continue
                }
                lassign [pt $a GetLocation $st] ax ay
                set tl [expr {6 * [string length $nm] + 4}]
                set arot 0
                catch {set arot [$a GetRotation $st]}
                if {$arot == 1 || $arot == 3} {
                    lappend obs [obox [expr {$ax - 14}] [expr {$ay - $tl}] [expr {$ax + 2}] [expr {$ay + $tl}] "net alias '$nm'"]
                } else {
                    lappend obs [obox $ax [expr {$ay - 14}] [expr {$ax + $tl}] [expr {$ay + 2}] "net alias '$nm'"]
                }
                set a [$ait NextAlias $st]
            }
            catch {delete_DboWireAliasesIter $ait}
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}

    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set ref [cstr $inst GetReference]
        lassign [bbox_of $inst $st] bx1 by1 bx2 by2
        set fb [full_box $inst]
        if {[llength $fb] == 4} {
            # body plus the reference/value text as Capture draws them
            lassign $fb fx1 fy1 fx2 fy2
            lappend obs [obox [expr {min($fx1,$bx1) - 4}] [expr {min($fy1,$by1) - 4}] [expr {max($fx2,$bx2) + 4}] [expr {max($fy2,$by2) + 4}] "part $ref or its labels"]
        } else {
            # padded for the reference/value/characteristic text drawn around the body
            lappend obs [obox [expr {$bx1 - 60}] [expr {$by1 - 20}] [expr {$bx2 + 70}] [expr {$by2 + 20}] "part $ref or its labels"]
        }
        set pit [$inst NewPinsIter $st]
        set pin [$pit NextPin $st]
        while {$pin != "NULL"} {
            lassign [pt $pin GetOffsetHotSpot $st] px py
            lassign [pt $pin GetOffsetStartPoint $st] qx qy
            lappend obs [obox $px $py $qx $qy "pin $ref.[cstr $pin GetPinNumber]"]
            set pin [$pit NextPin $st]
        }
        catch {delete_DboPartInstPinsIter $pit}
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}

    foreach {kind newc next del} {
        global  NewGlobalsIter           NextGlobal           delete_DboPageGlobalsIter
        offpage NewOffPageConnectorsIter NextOffPageConnector delete_DboPageOffPageConnectorsIter
        port    NewPortsIter             NextPort             delete_DboPagePortsIter
    } {
        if {$kind eq "offpage"} { set it [$page $newc $st $::IterDefs_ALL] } else { set it [$page $newc $st] }
        set o [$it $next $st]
        while {$o != "NULL"} {
            set nm [cstr $o GetName]
            lassign [bbox_of $o $st] bx1 by1 bx2 by2
            set fb [full_box $o]
            if {[llength $fb] == 4} {
                lassign $fb fx1 fy1 fx2 fy2
                lappend obs [obox [expr {min($fx1,$bx1) - 4}] [expr {min($fy1,$by1) - 4}] [expr {max($fx2,$bx2) + 4}] [expr {max($fy2,$by2) + 4}] "$kind symbol '$nm' or its name"]
            } else {
                # the name is drawn beside the symbol and is not part of its box
                set tw [expr {6 * [string length $nm] + 10}]
                lappend obs [obox [expr {$bx1 - $tw}] [expr {$by1 - 10}] [expr {$bx2 + $tw}] [expr {$by2 + 10}] "$kind symbol '$nm' or its name"]
            }
            set o [$it $next $st]
        }
        catch {$del $it}
    }

    # notes written on the page (their own boxes; the drawing loop below
    # does not see them)
    foreach t [comment_texts $page $st] {
        lassign $t bx1 by1 bx2 by2 txt
        lappend obs [obox [expr {$bx1 - 6}] [expr {$by1 - 6}] [expr {$bx2 + 6}] [expr {$by2 + 6}] "note '[string range $txt 0 40]'"]
    }

    # drawn boxes, lines and notes the engineer put on the page
    catch {
        set it [$page NewCommentGraphicsIter $st]
        set g [$it NextCommentGraphic $st]
        while {$g != "NULL"} {
            set fb [full_box $g]
            if {[llength $fb] == 4} {
                lassign $fb fx1 fy1 fx2 fy2
                lappend obs [obox [expr {$fx1 - 4}] [expr {$fy1 - 4}] [expr {$fx2 + 4}] [expr {$fy2 + 4}] "drawing or note"]
            }
            set g [$it NextCommentGraphic $st]
        }
        catch {delete_DboPageCommentGraphicsIter $it}
    }

    catch {
        set it [$page NewTitleBlocksIter $st]
        set t [$it NextTitleBlock $st]
        while {$t != "NULL"} {
            lassign [bbox_of $t $st] bx1 by1 bx2 by2
            lappend obs [obox $bx1 $by1 $bx2 $by2 "title block"]
            set t [$it NextTitleBlock $st]
        }
        catch {delete_DboPageTitleBlocksIter $it}
    }
    return $obs
}

proc ::orcadai::region_hit {obs x1 y1 x2 y2} {
    foreach o $obs {
        lassign $o ox1 oy1 ox2 oy2 desc
        if {$x1 <= $ox2 && $ox1 <= $x2 && $y1 <= $oy2 && $oy1 <= $y2} { return $desc }
    }
    return ""
}

# ---------------------------------------------------------- ids and rollback

proc ::orcadai::part_ids {page st} {
    set ids {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        lappend ids [$inst GetId $st]
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    return $ids
}

proc ::orcadai::inst_by_id {page st id} {
    set found ""
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        if {[$inst GetId $st] == $id} { set found $inst }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {$found eq ""} { error "part with id $id not found" }
    return $found
}

# ids of every wire, part and symbol on the page
proc ::orcadai::all_ids {page st} {
    set ids [part_ids $page $st]
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        lappend ids [$w GetId $st]
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    foreach s [symbols $page $st] { lappend ids [lindex $s 2] }
    return $ids
}

# Deletes everything that is on the page now but was not in $before.
proc ::orcadai::rollback {page st before} {
    set n 0
    foreach id [all_ids $page $st] {
        if {[lsearch -exact $before $id] < 0} {
            UnSelectAll
            SelectObjectById $id
            Delete
            incr n
        }
    }
    UnSelectAll
    return $n
}

# ------------------------------------------------------------ part geometry

# {{locx locy} {x1 y1 x2 y2} {{pinnum hx hy dx dy} ...}}
proc ::orcadai::measure_inst {inst st} {
    set pins {}
    set pit [$inst NewPinsIter $st]
    set pin [$pit NextPin $st]
    while {$pin != "NULL"} {
        lappend pins [concat [list [cstr $pin GetPinNumber]] [pin_geom $pin $st]]
        set pin [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    return [list [pt $inst GetLocation $st] [bbox_of $inst $st] $pins [full_box $inst]]
}

# Places a part at database coordinates (x,y), rotates it nrot times, returns its id.
#
# 0.7.17: everything that would make Capture stop on a modal dialog is checked
# first (library file, symbol in the library, page edge), and every quarter
# turn is checked: Capture leaves some symbols unturned without saying so.
proc ::orcadai::place_part {page st lib part x y nrot} {
    variable shape
    check_lib_part $lib $part
    page_check $page $x $y $x $y "placement point of $part"
    set key [string tolower "$lib|$part"]
    if {[info exists shape($key)]} {
        lassign $shape($key) a b c d
        page_check $page [expr {$x + $a}] [expr {$y + $b}] [expr {$x + $c}] [expr {$y + $d}] "body of $part"
    }
    set before [part_ids $page $st]
    UnSelectAll
    PlacePart [uu $page $x] [uu $page $y] $lib $part "" FALSE
    UnSelectAll
    set new {}
    foreach id [part_ids $page $st] {
        if {[lsearch -exact $before $id] < 0} { lappend new $id }
    }
    if {[llength $new] != 1} { error "expected exactly 1 new part after PlacePart, found [llength $new]" }
    set id [lindex $new 0]
    set inst [inst_by_id $page $st $id]
    lassign [pt $inst GetLocation $st] lx ly
    lassign [bbox_of $inst $st] b1 b2 b3 b4
    if {$nrot == 0} { set shape($key) [list [expr {$b1 - $lx}] [expr {$b2 - $ly}] [expr {$b3 - $lx}] [expr {$b4 - $ly}]] }
    set err ""
    for {set i 0} {$i < $nrot && $err eq ""} {incr i} {
        set inst [inst_by_id $page $st $id]
        lassign [bbox_of $inst $st] b1 b2 b3 b4
        # a quarter turn keeps the body within this distance of the placement point
        set r 0
        foreach {cx cy} [list $b1 $b2 $b3 $b4 $b1 $b4 $b3 $b2] { set r [expr {max($r, abs($cx - $lx) + abs($cy - $ly))}] }
        if {[catch {page_check $page [expr {$lx - $r}] [expr {$ly - $r}] [expr {$lx + $r}] [expr {$ly + $r}] "turning $part"} e]} { set err $e; break }
        set r0 [place_rot $inst $st]
        if {$r0 < 0} {
            # rotation cannot be read on this Capture: turn without checking
            UnSelectAll; SelectObjectById $id; Rotate; UnSelectAll
            continue
        }
        foreach try {1 2} {
            UnSelectAll
            SelectObjectById $id
            Rotate
            UnSelectAll
            if {[place_rot [inst_by_id $page $st $id] $st] != $r0} break
        }
        if {[place_rot [inst_by_id $page $st $id] $st] == $r0} {
            set err "NOT TURNED: Capture left $part ($lib) unturned (rotation stays $r0); place it with rot 0, or turn it in Capture"
        }
    }
    UnSelectAll
    if {$err ne ""} {
        SelectObjectById $id
        Delete
        UnSelectAll
        error "$err; part removed again"
    }
    return $id
}

# quarter turns of a placed part (0..3); -1 when it cannot be read
proc ::orcadai::place_rot {inst st} {
    set r -1
    catch {set r [[DboPartInstToDboPlacedInst $inst] GetRotation $st]}
    return $r
}

# Places the part once in a free area to learn its shape, then deletes it.
# Returns {nrot rel_bbox rel_pins}: how many rotations make it vertical (one
# pin up, one pin down), and its body box and pins relative to the placement point.
proc ::orcadai::probe_geom {page st lib part px py {orient v}} {
    set id [place_part $page $st $lib $part $px $py 0]
    set nrot 0
    set err ""
    # v: one pin up, one pin down; h: one pin left, one pin right
    set ix [expr {$orient eq "h" ? 3 : 4}]
    while 1 {
        set m [measure_inst [inst_by_id $page $st $id] $st]
        set pins [lindex $m 2]
        if {[llength $pins] != 2} { set err "part '$part' has [llength $pins] pins; this template needs a 2-pin part"; break }
        set dys [lsort -integer [list [lindex $pins 0 $ix] [lindex $pins 1 $ix]]]
        if {$dys eq "-1 1"} break
        if {$nrot >= 3} { set err "cannot orient part '$part' with its pins [expr {$orient eq "h" ? "left and right" : "up and down"}]"; break }
        UnSelectAll
        SelectObjectById $id
        Rotate
        UnSelectAll
        incr nrot
    }
    UnSelectAll
    SelectObjectById $id
    Delete
    UnSelectAll
    if {$err ne ""} { error $err }
    lassign [lindex $m 1] bx1 by1 bx2 by2
    set rel_bbox [list [expr {$bx1 - $px}] [expr {$by1 - $py}] [expr {$bx2 - $px}] [expr {$by2 - $py}]]
    # body + reference/value text; the probe part carries library defaults, so
    # leave room for a longer value text on the side the text is drawn
    set rel_full {}
    if {[llength [lindex $m 3]] == 4} {
        lassign [lindex $m 3] fx1 fy1 fx2 fy2
        set fx1 [expr {min($fx1,$bx1)}]; set fy1 [expr {min($fy1,$by1)}]
        set fx2 [expr {max($fx2,$bx2)}]; set fy2 [expr {max($fy2,$by2)}]
        if {$fx2 > $bx2} { incr fx2 30 }
        if {$fx1 < $bx1} { incr fx1 -30 }
        set rel_full [list [expr {$fx1 - $px}] [expr {$fy1 - $py}] [expr {$fx2 - $px}] [expr {$fy2 - $py}]]
    }
    set rel_pins {}
    foreach p $pins {
        lassign $p num hx hy dx dy
        lappend rel_pins [list $num [expr {$hx - $px}] [expr {$hy - $py}] $dx $dy]
    }
    return [list $nrot $rel_bbox $rel_pins $rel_full]
}

# Boxes (relative to the placement point) the part and its two connections will occupy.
proc ::orcadai::needed_boxes {rel_bbox rel_pins top bottom {rel_full {}}} {
    lassign $rel_bbox bx1 by1 bx2 by2
    if {[llength $rel_full] == 4} {
        set boxes [list $rel_full]
    } else {
        set boxes [list [list $bx1 [expr {$by1 - 10}] [expr {$bx2 + 70}] [expr {$by2 + 10}]]]
    }
    foreach p $rel_pins {
        lassign $p num hx hy dx dy
        set conn [expr {($dy < 0 || $dx < 0) ? $top : $bottom}]
        if {[lindex $conn 0] eq "alias" && $dx != 0} {
            # horizontal stub with the net name written above it
            # 0.4 in more than the name needs, so the part's own reference /
            # value text above the line stays clear of the net name
            set ex [expr {$hx + $dx * ([alias_len [lindex $conn 1]] + 40)}]
            lappend boxes [list [expr {min($hx,$ex)}] [expr {$hy - 16}] [expr {max($hx,$ex)}] [expr {$hy + 4}]]
        } elseif {[lindex $conn 0] eq "alias"} {
            # up/down pin: 0.2 in down/up, then the name on a horizontal leg
            # (left or right, whichever is free: reserve the right one)
            set ey [expr {$hy + $dy * 20}]
            set L [expr {[alias_len [lindex $conn 1]] + 10}]
            lappend boxes [list [expr {$hx - 2}] [expr {min($hy,$ey) - 14}] [expr {$hx + $L}] [expr {max($hy,$ey) + 4}]]
        } elseif {$dx != 0} {
            # power / ground symbol at the end of a horizontal stub
            set ex [expr {$hx + $dx * [::orcadai::style::stub [lindex $conn 0] 1]}]
            set tw [expr {6 * [string length [lindex $conn 3]] + 20}]
            set up [expr {[lindex $conn 0] eq "power" ? -1 : 1}]
            lappend boxes [list [expr {min($hx,$ex)}] [expr {$hy - 2}] [expr {max($hx,$ex)}] [expr {$hy + 2}]]
            lappend boxes [list [expr {$ex - 15}] [expr {min($hy, $hy + $up * 40)}] [expr {$ex + $tw}] [expr {max($hy, $hy + $up * 40)}]]
            continue
        } else {
            set ey [expr {$hy + $dy * [::orcadai::style::stub [lindex $conn 0]]}]
            set sy [expr {$ey + $dy * 30}]
            lappend boxes [list $hx [expr {min($hy,$ey)}] $hx [expr {max($hy,$ey)}]]
            set tw [expr {6 * [string length [lindex $conn 3]] + 20}]
            lappend boxes [list [expr {$hx - 15}] [expr {min($ey,$sy)}] [expr {$hx + $tw}] [expr {max($ey,$sy)}]]
        }
    }
    return $boxes
}

# Occupancy grid of the page: cell i,j covers x from 10i to 10i+10 and y
# from 10j to 10j+10. A cell is busy when an obstacle, grown by the clearance
# margin, touches it. The caller's array gets a summed-area table: occ(i,j) is
# the number of busy cells with column < i and row < j, so any rectangle can
# be tested in constant time. Cells outside the page count as busy.
proc ::orcadai::occ_load {occVar obs W H m} {
    upvar $occVar occ
    array unset occ
    set NX [expr {int(ceil($W / 10.0)) + 1}]
    set NY [expr {int(ceil($H / 10.0)) + 1}]
    array set busy {}
    foreach o $obs {
        lassign $o x1 y1 x2 y2
        set i1 [expr {max(0, int(floor(($x1 - $m) / 10.0)))}]
        set i2 [expr {min($NX - 1, int(floor(($x2 + $m) / 10.0)))}]
        set j1 [expr {max(0, int(floor(($y1 - $m) / 10.0)))}]
        set j2 [expr {min($NY - 1, int(floor(($y2 + $m) / 10.0)))}]
        for {set i $i1} {$i <= $i2} {incr i} {
            for {set j $j1} {$j <= $j2} {incr j} { set busy($i,$j) 1 }
        }
    }
    for {set i 0} {$i <= $NX} {incr i} { set occ($i,0) 0 }
    for {set j 0} {$j <= $NY} {incr j} { set occ(0,$j) 0 }
    for {set i 1} {$i <= $NX} {incr i} {
        set row 0
        set im [expr {$i - 1}]
        for {set j 1} {$j <= $NY} {incr j} {
            set jm [expr {$j - 1}]
            if {[info exists busy($im,$jm)]} { incr row }
            set occ($i,$j) [expr {$occ($im,$j) + $row}]
        }
    }
    set occ(dims) [list $NX $NY]
}

# Number of busy cells under the rectangle x1,y1 - x2,y2.
proc ::orcadai::occ_count {occVar x1 y1 x2 y2} {
    upvar $occVar occ
    lassign $occ(dims) NX NY
    set i1 [expr {int(floor($x1 / 10.0))}]; set i2 [expr {int(floor($x2 / 10.0))}]
    set j1 [expr {int(floor($y1 / 10.0))}]; set j2 [expr {int(floor($y2 / 10.0))}]
    if {$i1 < 1 || $j1 < 1 || $i2 >= $NX - 1 || $j2 >= $NY - 1} { return 1 }
    incr i2; incr j2
    return [expr {$occ($i2,$j2) - $occ($i1,$j2) - $occ($i2,$j1) + $occ($i1,$j1)}]
}

proc ::orcadai::boxes_free {occVar boxes gx gy} {
    upvar $occVar occ
    foreach b $boxes {
        lassign $b x1 y1 x2 y2
        if {[occ_count occ [expr {$gx + $x1}] [expr {$gy + $y1}] [expr {$gx + $x2}] [expr {$gy + $y2}]]} { return 0 }
    }
    return 1
}

# Nearest grid point to the target (tx,ty), anywhere on the page, where all
# $boxes (relative to the placement point) are free of obstacles grown by a
# clearance margin and inside the usable page area. Positions on the side the
# target pin points to are preferred; $radius only sets how strongly.
proc ::orcadai::find_spot {obs boxes tx ty tdx tdy radius W H} {
    set m 10
    if {$W > 1e8 || $H > 1e8} { set W 4400; set H 3400 }
    occ_load occ $obs $W $H $m
    set cands {}
    for {set gx 0} {$gx <= $W} {incr gx 10} {
        set ddx [expr {$gx - $tx}]
        for {set gy 0} {$gy <= $H} {incr gy 10} {
            set ddy [expr {$gy - $ty}]
            set d [expr {abs($ddx) + abs($ddy)}]
            if {$ddx * $tdx + $ddy * $tdy < 0} { set d [expr {$d + 2 * $radius}] }
            lappend cands [list $d $gx $gy]
        }
    }
    set tried 0
    foreach c [lsort -real -index 0 $cands] {
        lassign $c d gx gy
        incr tried
        if {[boxes_free occ $boxes $gx $gy]} { return [list $gx $gy] }
    }
    error "NO SPACE: no free position anywhere on the page ($tried positions tried, page ${W}x${H})"
}

# Page width and height in database units. On an inch page Capture reports the
# page size in 1/1000 inch (9700 x 7200 for size A) while coordinates are in
# 1/granularity inch. Metric pages are not handled yet: no limit is applied.
proc ::orcadai::page_size {page} {
    set W 1e9
    set H 1e9
    catch {
        if {![$page GetIsMetric]} {
            set g [$page GetPhysicalGranularity]
            set W [expr {[$page GetPageWidth] * $g / 1000.0}]
            set H [expr {[$page GetPageHeight] * $g / 1000.0}]
        }
    }
    return [list $W $H]
}

# Next free reference for a prefix: one more than the highest "<prefix><digits>"
# used on any page of the design.
proc ::orcadai::next_reference {page prefix} {
    set st [DboState]
    set design [[$page GetOwner] GetOwner]
    set max 0
    set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            while {$inst != "NULL"} {
                if {[regexp "^${prefix}(\\d+)\$" [cstr $inst GetReference] -> n]} {
                    scan $n %d n
                    if {$n > $max} { set max $n }
                }
                set inst [$it NextPartInst $st]
            }
            catch {delete_DboPagePartInstsIter $it}
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    return "$prefix[expr {$max + 1}]"
}

proc ::orcadai::set_prop {obj name value} {
    set n [DboTclHelper_sMakeCString $name]
    set v [DboTclHelper_sMakeCString $value]
    $obj SetEffectivePropStringValue $n $v
}

# ------------------------------------------------------------ public commands

# top / bottom describe what the upper and lower pin connect to:
#     {alias NET}   {power LIB SYMBOL NAME}   {ground LIB SYMBOL NAME}
# target_net: the net the target pin must be on. If the pin is unconnected it
# is given a stub + alias with this name.
# props: optional list of {name value name value ...} written onto the new part,
# used to carry the fields of a part found in the CIS part database.
proc ::orcadai::add_two_pin {ref pin lib part value top bottom {target_net ""} {radius 300} {props {}} {at {}}} {
    variable geom
    set st [DboState]
    set page [GetActivePage]
    guard $page
    foreach c [list $top $bottom] {
        set k [lindex $c 0]
        if {!(($k eq "alias" && [llength $c] == 2) || ($k in {power ground} && [llength $c] == 4))} {
            error "bad connection spec '$c'"
        }
    }
    set before [all_ids $page $st]
    if {[catch {
        lassign [find_pin $page $ref $pin $st] tinst tpin
        set cur [netname $tpin $st]
        set made_target 0
        if {$cur eq ""} {
            if {$target_net eq ""} { error "target pin $ref.$pin is unconnected; a net name is required" }
            connect_pin_alias $ref $pin $target_net
            set made_target 1
        } elseif {$target_net ne "" && ![string equal -nocase $cur $target_net]} {
            error "target pin $ref.$pin is on net '$cur', not '$target_net'"
        }
        lassign [find_pin $page $ref $pin $st] tinst tpin
        lassign [pin_geom $tpin $st] tx ty tdx tdy

        set obs [obstacles $page $st]
        lassign [page_size $page] W H

        # series parts (net name on both ends) are drawn in the signal line
        set orient v
        if {[lindex $top 0] eq "alias" && [lindex $bottom 0] eq "alias" && $::orcadai::style::P(series_horizontal)} { set orient h }
        # pull-ups and pull-downs lie horizontally too, like a column row:
        # rail (left) - resistor - net name (right), or name - resistor - GND
        if {(([lindex $top 0] eq "power" && [lindex $bottom 0] eq "alias") || ([lindex $top 0] eq "alias" && [lindex $bottom 0] eq "ground")) && $::orcadai::style::P(pull_horizontal)} { set orient h }
        set key "$lib|$part[expr {$orient eq "h" ? "|h" : ""}]"
        # entries cached by an older engine version lack the label box
        if {[info exists geom($key)] && [llength $geom($key)] < 4} { unset geom($key) }
        if {![info exists geom($key)]} {
            lassign [find_spot $obs [list [list -60 -60 60 60]] $tx $ty $tdx $tdy [expr {$radius * 2}] $W $H] px py
            set geom($key) [probe_geom $page $st $lib $part $px $py $orient]
        }
        lassign $geom($key) nrot rel_bbox rel_pins rel_full
        set boxes [needed_boxes $rel_bbox $rel_pins $top $bottom $rel_full]
        if {[llength $at] == 2} {
            # caller-chosen placement point (database units, snapped to the grid)
            lassign $at gx gy
            set gx [expr {int(round($gx / 10.0)) * 10}]
            set gy [expr {int(round($gy / 10.0)) * 10}]
            if {$W > 1e8 || $H > 1e8} { set W 4400; set H 3400 }
            occ_load occ $obs $W $H 10
            if {![boxes_free occ $boxes $gx $gy]} {
                set hit ""
                foreach b $boxes {
                    lassign $b x1 y1 x2 y2
                    set hit [region_hit $obs [expr {$gx + $x1 - 10}] [expr {$gy + $y1 - 10}] [expr {$gx + $x2 + 10}] [expr {$gy + $y2 + 10}]]
                    if {$hit ne ""} break
                }
                error "SPOT TAKEN at $gx,$gy[expr {$hit ne {} ? ": $hit" : ": outside the usable page area"}]"
            }
        } else {
            lassign [find_spot $obs $boxes $tx $ty $tdx $tdy $radius $W $H] gx gy
        }
        # footprint of part + connections, for callers lining parts up
        set ux1 1e9; set ux2 -1e9
        foreach b $boxes { set ux1 [expr {min($ux1, [lindex $b 0])}]; set ux2 [expr {max($ux2, [lindex $b 2])}] }
        set pitch [expr {int(ceil(($ux2 - $ux1 + 20) / 10.0)) * 10}]

        set id [place_part $page $st $lib $part $gx $gy $nrot]
        set inst [inst_by_id $page $st $id]
        set m [measure_inst $inst $st]
        lassign [lindex $m 1] ax1 ay1 ax2 ay2
        lassign $rel_bbox rx1 ry1 rx2 ry2
        if {$ax1 != $gx + $rx1 || $ay1 != $gy + $ry1 || $ax2 != $gx + $rx2 || $ay2 != $gy + $ry2} {
            error "part landed at ($ax1,$ay1,$ax2,$ay2), expected ([expr {$gx+$rx1}],[expr {$gy+$ry1}],[expr {$gx+$rx2}],[expr {$gy+$ry2}])"
        }
        lassign [lindex $m 0] lx ly

        # an unannotated reference such as "R?" gets the next free number in the design
        set rnote ""
        set oldref [cstr $inst GetReference]
        if {[regexp {^([A-Za-z_]+)\?$} $oldref -> pfx]} {
            set newref [next_reference $page $pfx]
            set_prop [inst_by_id $page $st $id] "Part Reference" $newref
            set got [cstr [inst_by_id $page $st $id] GetReference]
            if {$got ne $newref} { set rnote "  WARNING: reference reads back as '$got', wanted '$newref'" }
        }
        set inst [inst_by_id $page $st $id]
        set pref "[cstr $inst GetReference]@$lx,$ly"

        set vnote ""
        if {$value ne ""} {
            set_prop $inst "Value" $value
            set got [cstr [inst_by_id $page $st $id] GetPartValue]
            if {$got ne $value} { set vnote "  WARNING: value reads back as '$got'" }
        }
        foreach {pn pv} $props {
            set_prop [inst_by_id $page $st $id] $pn $pv
        }
        # marks the part as placed by this engine, so remove_two_pin may delete it
        set_prop [inst_by_id $page $st $id] ORCADAI_PLACED 1
        # reference / value texts where the design normally has them
        catch {::orcadai::style::apply_texts $page [inst_by_id $page $st $id]}

        set nets {}
        set detail {}
        foreach p [lindex $m 2] {
            lassign $p num hx hy dx dy
            set conn [expr {($dy < 0 || $dx < 0) ? $top : $bottom}]
            if {[lindex $conn 0] eq "alias"} {
                set alen [expr {$dx != 0 ? [alias_len [lindex $conn 1]] + 40 : 0}]
                lappend detail [connect_pin_alias $pref $num [lindex $conn 1] $alen]
                lappend nets "$num=[lindex $conn 1]"
            } else {
                lappend detail [connect_pin_power $pref $num [lindex $conn 0] [lindex $conn 1] [lindex $conn 2] [lindex $conn 3] [::orcadai::style::stub [lindex $conn 0] [expr {$dx != 0}]]]
                lappend nets "$num=[lindex $conn 3]"
            }
        }
        set result "OK placed $part '$value' as $pref spot=$gx,$gy pitch=$pitch (rotations=$nrot) pins: [join $nets { }]; target $ref.$pin on '[netname [lindex [find_pin $page $ref $pin $st] 1] $st]' (new target stub=$made_target)$vnote$rnote  \[[join $detail { / }]\]"
    } msg]} {
        set n [rollback $page $st $before]
        error "$msg  -- rolled back $n object(s)"
    }
    return $result
}

# Removes a two-pin part placed by add_two_pin, together with the stub wire on
# each pin and the power/ground symbol at the end of a stub.
proc ::orcadai::remove_two_pin {ref {force 0}} {
    set st [DboState]
    set page [GetActivePage]
    guard $page
    set ids {}
    set ends {}
    set inst ""
    set it [$page NewPartInstsIter $st]
    set i [$it NextPartInst $st]
    while {$i != "NULL"} {
        if {[cstr $i GetReference] eq $ref} { set inst $i }
        set i [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {$inst eq ""} { return "nothing to remove: no part $ref on this page" }
    set c [DboTclHelper_sMakeCString ORCADAI_PLACED]
    set v [DboTclHelper_sMakeCString]
    catch {$inst GetEffectivePropStringValue $c $v}
    if {[DboTclHelper_sGetConstCharPtr $v] ne "1" && !$force} {
        error "$ref was not placed by this engine; it is not removed"
    }
    # a capacitor of a decap row: the whole row goes, rails and symbols included
    set c [DboTclHelper_sMakeCString ORCADAI_ROW]
    set v [DboTclHelper_sMakeCString]
    catch {$inst GetEffectivePropStringValue $c $v}
    set rowid [DboTclHelper_sGetConstCharPtr $v]
    if {$rowid ne ""} {
        set c [DboTclHelper_sMakeCString ORCADAI_ROW_OBJS]
        set v [DboTclHelper_sMakeCString]
        catch {$inst GetEffectivePropStringValue $c $v}
        set objs [split [DboTclHelper_sGetConstCharPtr $v] ,]
        set exist [all_ids $page $st]
        set del {}
        set refs {}
        set it [$page NewPartInstsIter $st]
        set i [$it NextPartInst $st]
        while {$i != "NULL"} {
            set c [DboTclHelper_sMakeCString ORCADAI_ROW]
            set v [DboTclHelper_sMakeCString]
            catch {$i GetEffectivePropStringValue $c $v}
            if {[DboTclHelper_sGetConstCharPtr $v] eq $rowid} { lappend del [$i GetId $st]; lappend refs [cstr $i GetReference] }
            set i [$it NextPartInst $st]
        }
        catch {delete_DboPagePartInstsIter $it}
        foreach o $objs { if {$o ne "" && [lsearch -exact $exist $o] >= 0} { lappend del $o } }
        delete_ids $del
        return "removed row [join [lsort $refs] { }] and [expr {[llength $del] - [llength $refs]}] attached object(s)"
    }
    lappend ids [$inst GetId $st]
    set hots {}
    set pit [$inst NewPinsIter $st]
    set pin [$pit NextPin $st]
    while {$pin != "NULL"} {
        lappend hots [pt $pin GetOffsetHotSpot $st]
        set pin [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        set s [pt $w GetStartPoint $st]
        set e [pt $w GetEndPoint $st]
        if {[lsearch -exact $hots $s] >= 0} { lappend ids [$w GetId $st]; lappend ends $e }
        if {[lsearch -exact $hots $e] >= 0} { lappend ids [$w GetId $st]; lappend ends $s }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    set syms [symbols $page $st]
    if {$force} { stubs_only $page $st $inst $ids $ends $syms }
    foreach s $syms {
        if {[lindex $s 0] eq "global" && [lsearch -exact $ends [lindex $s 4]] >= 0} { lappend ids [lindex $s 2] }
    }
    delete_ids $ids
    return "removed $ref and [expr {[llength $ids] - 1}] attached object(s)"
}

# For a forced removal of a part the engine did not place: every wire that
# would be deleted with it must be a dead-end stub. Its far end may carry a
# net alias or a power/ground symbol, but must not touch any other wire, any
# other pin, an off-page connector or a port; otherwise deleting the wire
# would cut a connection of some other part, so nothing is removed.
proc ::orcadai::stubs_only {page st inst ids ends syms} {
    set myid [$inst GetId $st]
    set bad {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        if {[lsearch -exact $ids [$w GetId $st]] < 0} {
            lassign [pt $w GetStartPoint $st] x1 y1
            lassign [pt $w GetEndPoint $st] x2 y2
            foreach e $ends {
                lassign $e ex ey
                if {$ex >= min($x1,$x2) && $ex <= max($x1,$x2) && $ey >= min($y1,$y2) && $ey <= max($y1,$y2)
                    && (($x1 == $x2 && $ex == $x1) || ($y1 == $y2 && $ey == $y1))} {
                    lappend bad "wire end $ex,$ey touches another wire ([cstr $w GetNetName])"
                }
            }
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    set it [$page NewPartInstsIter $st]
    set i [$it NextPartInst $st]
    while {$i != "NULL"} {
        if {[$i GetId $st] != $myid} {
            set pit [$i NewPinsIter $st]
            set pin [$pit NextPin $st]
            while {$pin != "NULL"} {
                set h [pt $pin GetOffsetHotSpot $st]
                if {[lsearch -exact $ends $h] >= 0} { lappend bad "wire end $h touches pin [cstr $i GetReference].[cstr $pin GetPinNumber]" }
                set pin [$pit NextPin $st]
            }
            catch {delete_DboPartInstPinsIter $pit}
        }
        set i [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    foreach s $syms {
        if {[lindex $s 0] ne "global" && [lsearch -exact $ends [lindex $s 4]] >= 0} { lappend bad "wire end [lindex $s 4] touches [lindex $s 0] [lindex $s 1]" }
    }
    if {[llength $bad]} {
        error "not removed: [cstr $inst GetReference] is wired to other things, removing it would cut them: [join [lsort -unique $bad] {; }]"
    }
}

# Resistor from the target pin's net up to a power rail.
proc ::orcadai::add_pullup {ref pin lib part value plib psym pname {net ""} {radius 300} {props {}}} {
    set n [target_net_name $ref $pin $net]
    return [add_two_pin $ref $pin $lib $part $value [list power $plib $psym $pname] [list alias $n] $n $radius $props]
}

# Library and symbol name of an existing power/ground symbol on the active
# page, so a new one can be placed with exactly the same symbol.
proc ::orcadai::power_like {name} {
    set st [DboState]
    set page [GetActivePage]
    set r ""
    set it [$page NewGlobalsIter $st]
    set o [$it NextGlobal $st]
    while {$o != "NULL"} {
        if {$r eq "" && [cstr $o GetName] eq $name} {
            set r [list [cstr $o GetSourceLibName] [cstr $o GetSourceSymbolName]]
        }
        set o [$it NextGlobal $st]
    }
    catch {delete_DboPageGlobalsIter $it}
    if {$r eq ""} { error "no power/ground symbol named '$name' on this page to copy from" }
    return $r
}

# Library and package name of an existing part on the active page, so a new
# part can be placed from exactly the same library symbol.
proc ::orcadai::part_source {ref} {
    set st [DboState]
    set inst [find_part [GetActivePage] $ref $st]
    set pl [DboPartInstToDboPlacedInst $inst]
    return [list [cstr $pl GetSourceLibName] [cstr $pl GetSourcePackageName]]
}

# Resistor from the target pin's net down to ground.
proc ::orcadai::add_pulldown {ref pin lib part value glib gsym gname {net ""} {radius 300} {props {}}} {
    set n [target_net_name $ref $pin $net]
    return [add_two_pin $ref $pin $lib $part $value [list alias $n] [list ground $glib $gsym $gname] $n $radius $props]
}

proc ::orcadai::has_power_symbol {name} {
    set st [DboState]
    foreach s [symbols [GetActivePage] $st] {
        if {[lindex $s 0] eq "global" && [lindex $s 1] eq $name} { return 1 }
    }
    return 0
}

# Decoupling capacitor between the target pin's power net and ground. If the
# page already has a power symbol with the net's name it is copied onto the
# capacitor's upper pin; otherwise the upper pin gets the net name as an alias.
# The ground symbol is copied from an existing one called $gname.
proc ::orcadai::add_decap {ref pin lib part value gname {radius 300} {props {}} {at {}}} {
    set n [target_net_name $ref $pin ""]
    if {[has_power_symbol $n]} {
        set top [list power @copy "" $n]
    } else {
        set top [list alias $n]
    }
    return [add_two_pin $ref $pin $lib $part $value $top [list ground @copy "" $gname] $n $radius $props $at]
}

# Series resistor by net name: one end joins the target pin's net, the other
# end starts the new net $newnet. The resistor is placed near the pin and
# connected by name; it is not inserted into an existing wire.
proc ::orcadai::add_series {ref pin lib part value newnet {net ""} {radius 300} {props {}} {at {}}} {
    set n [target_net_name $ref $pin $net]
    if {[string equal -nocase $n $newnet]} { error "the new net must have a different name from the target net '$n'" }
    return [add_two_pin $ref $pin $lib $part $value [list alias $n] [list alias $newnet] $n $radius $props $at]
}

# The database fields carried by an existing part, as a {name value ...} list
# that can be given to the add_* commands to place another part of the same kind.
proc ::orcadai::props_like {ref {names {Part_Number Description Tolerance Characteristic {PCB Footprint} Package ProcessType Manufacture_Part_Number Manufacture}}} {
    set st [DboState]
    set inst [find_part [GetActivePage] $ref $st]
    set out {}
    foreach n $names {
        set c [DboTclHelper_sMakeCString $n]
        set v [DboTclHelper_sMakeCString]
        if {![catch {$inst GetEffectivePropStringValue $c $v}]} {
            set s [DboTclHelper_sGetConstCharPtr $v]
            if {$s ne ""} { lappend out $n $s }
        }
    }
    return $out
}

# The net name to use for the new part's signal end: the target pin's existing
# net if it has a proper name, otherwise the name supplied by the caller.
proc ::orcadai::target_net_name {ref pin net} {
    set st [DboState]
    set page [GetActivePage]
    set cur [netname [lindex [find_pin $page $ref $pin $st] 1] $st]
    if {$cur eq ""} {
        if {$net eq ""} { error "target pin $ref.$pin is unconnected; give the net a name" }
        return $net
    }
    if {[regexp {^N[0-9]+$} $cur]} {
        error "target pin $ref.$pin is on unnamed net '$cur'; put a net alias on it first so the new part can join by name"
    }
    if {$net ne "" && ![string equal -nocase $cur $net]} { error "target pin $ref.$pin is on net '$cur', not '$net'" }
    return $cur
}
