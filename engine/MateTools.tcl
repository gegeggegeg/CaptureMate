# MateTools.tcl -- CaptureMate engine 0.7.25
#
# Added after redrawing a page from scratch (2026-11), where
# about half of the calls went into working around these gaps:
#
#   server tools
#     open_design PATH ?PAGE? ?FORCE?   open a project (.opj) or design (.DSN) that
#                                       is on disk and make one of its pages active
#     reload                            load the engine's own Tcl files again (after
#                                       an update) without restarting Capture
#   run_engine commands (RunTools.tcl)
#     lib.pins PARTNUMBER ?'ROT ROT'?   where the pins of a database part land,
#                                       relative to the placement point, per rotation
#                                       (trial placement on the active page, removed)
#     eco.place_pin PARTNUMBER PIN X Y ?ROT? ?REF? ?MIRROR? ?LIB|-?
#                                       place a database part so that pin PIN lands
#                                       on (X,Y), database units
#   changed in EcoTools.tcl
#     eco.branch_offpage X Y EX EY NAME ?auto|in|out|bi?   direction as eco.offpage;
#                                       may name an automatically named net
#     eco.offpage                       accepts a pin whose stub is on an
#                                       automatically named net
#
# ASCII only. Every command that changes the design refuses designs outside
# write_allow, reads its result back and saves nothing.

namespace eval ::mate {
    variable version 0.7.32
}

# ------------------------------------------------------------------ open_design

# .DSN a project file points at ("" when it cannot be told)
proc ::mate::dsn_of_opj {opj} {
    set dsn ""
    catch {
        set h [open $opj r]
        set txt [read $h]
        close $h
        if {[regexp -nocase {\(File\s+"([^"]+\.dsn)"} $txt -> rel]} {
            set rel [string map [list \\\\ / \\ /] $rel]
            if {[file pathtype $rel] eq "relative"} { set dsn [file normalize [file join [file dirname $opj] $rel]] } else { set dsn [file normalize $rel] }
        }
    }
    return $dsn
}

# {schematic page} pairs of a design object, in the order Capture lists them
proc ::mate::pages_of {design} {
    set st [DboState]
    set out {}
    set sit [$design NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set sname [::orcadai::cstr $sch GetName]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            lappend out [list $sname [::orcadai::cstr $pg GetName]]
            set pg [$pit NextPage $st]
        }
        catch {delete_DboSchematicPagesIter $pit}
        set v [$sit NextView $st]
    }
    catch {delete_DboLibViewsIter $sit}
    return $out
}

# Number of the Project Manager that has this project open in this Capture, or
# "" when it is not open here. (Capture numbers them from 1; a closed one leaves
# a gap.)
proc ::mate::pm_of {opj dsn} {
    for {set i 1} {$i <= 60} {incr i} {
        set n ""
        if {[catch {set n [GetPMOpjNameFromPMID $i]}] || $n eq ""} continue
        if {$opj ne "" && [string equal -nocase [file normalize $n] [file normalize $opj]]} { return $i }
        set d [dsn_of_opj $n]
        if {$d ne "" && [string equal -nocase $d [file normalize $dsn]]} { return $i }
    }
    return ""
}

# Open a project or design that is on disk and make a page of it active, so the
# other tools have a design to work on. Reading only: what may be edited is
# still decided by write_allow.
proc ::orcadai::open_design {path {pagename ""} {force 0}} {
    set path [file normalize [string map [list \\ /] $path]]
    set ext [string tolower [file extension $path]]
    if {$ext ni {.opj .dsn}} { error "give the full path of an .opj project or a .DSN design, got '$path'" }
    if {![file exists $path]} { error "file not found: [file nativename $path]" }
    set base [file rootname $path]
    if {$ext eq ".opj"} {
        set opj $path
        set dsn [::mate::dsn_of_opj $opj]
        if {$dsn eq ""} { set dsn $base.DSN }
    } else {
        set dsn $path
        set opj ""
        if {[file exists $base.opj]} { set opj $base.opj }
    }

    # already the active design: only the page needs changing
    set active ""
    catch {
        set p [GetActivePage]
        if {$p ne "NULL" && $p ne ""} { set active [design_path $p] }
    }
    set same [expr {$active ne "" && [string equal -nocase [file normalize $active] [file normalize $dsn]]}]
    set note ""
    if {$same && $pagename eq ""} {
        return "already the active design: $active, active page '[cstr [GetActivePage] GetName]'; editable: [expr {[write_ok $active] ? {yes} : {no (outside the allowed area; read and check only)}}]"
    }
    if {!$same} {
        # open in this Capture, but another window is active: Open does not bring
        # it forward and no window-switching command was found (tried 2026-11-30:
        # Open, SwitchTab, ChangeActiveWindow), so say what to click
        set pm [::mate::pm_of $opj $dsn]
        if {$pm ne ""} {
            error "OPEN BUT NOT ACTIVE: [file nativename $dsn] is already open in this Capture (project $pm), but another window is active and the engine cannot switch windows: click one of its page tabs (or its .dsn in the Project Manager) in Capture, then call status."
        }
        # a lock file without the design being open here: another Capture has it
        # (it would stop on a dialog that nothing here can answer), or the lock was
        # left behind by a crash
        set lck [file rootname $dsn].DSNlck
        if {[file exists $lck] && !$force} {
            error "LOCKED: [file nativename $lck] exists but the design is not open in this Capture: it is open in another Capture (close it there), or the lock file was left behind by a crash (then call again with force). Not opened, to avoid a dialog box that would block Capture."
        }
        Open [file nativename [expr {$opj ne "" ? $opj : $dsn}]]
    }

    # the pages: from the session (works without anything selected in the
    # Project Manager), else from the active Project Manager design
    set st [DboState]
    set d NULL
    set sess $::DboSession_s_pDboSession
    set c [DboTclHelper_sMakeCString [file nativename $dsn]]
    if {[catch {set d [DboSession_GetDesignAndSchematics $sess $c $st]}]} {
        catch {set d [$sess GetDesignAndSchematics $c $st]}
    }
    if {$d eq "NULL" || $d eq ""} { catch {set d [GetActivePMDesign]} }
    set pages {}
    if {$d ne "NULL" && $d ne ""} { catch {set pages [::mate::pages_of $d]} }
    if {![llength $pages]} {
        return "opened [file nativename $path], but its pages could not be read: click the .dsn in the Project Manager (or open a page), then call status"
    }
    set pick ""
    if {$pagename ne ""} {
        foreach sp $pages { if {[lindex $sp 1] eq $pagename} { set pick $sp; break } }
        if {$pick eq ""} { set note "; page '$pagename' not found, opened the first page instead" }
    }
    if {$pick eq ""} { set pick [lindex $pages 0] }
    lassign $pick sch pg
    OPage $sch $pg
    set page ""
    catch {set page [GetActivePage]}
    if {$page eq "" || $page eq "NULL"} { error "opened [file nativename $path], but page '$pg' of '$sch' did not become active" }
    set got [design_path $page]
    if {![string equal -nocase [file normalize $got] [file normalize $dsn]]} {
        error "opened [file nativename $path], but the active page belongs to '$got'"
    }
    set editable [expr {[write_ok $got] ? "yes" : "no (outside the allowed area; read and check only)"}]
    return "opened $got: [llength $pages] page(s), active page '[cstr $page GetName]' of '$sch'; editable: $editable$note"
}

# ----------------------------------------------------------------------- reload

# Load the engine's own files again from its folder. The listener, the write
# pattern and the log stay as they are.
proc ::mate::reload {} {
    set f [file join $::orcadai::srv::dir server.tcl]
    if {![file exists $f]} { error "$f not found" }
    uplevel #0 [list source $f]
    return "engine files loaded again from $::orcadai::srv::dir: [dict size $::orcadai::srv::tools] tools, [dict size $::orcadai::run::cmds] run commands, MateTools $::mate::version"
}

# --------------------------------------------------------------------- lib.pins

# pins of a part instance: {number name hx hy}
proc ::mate::inst_pins {inst st} {
    set pins {}
    set pit [$inst NewPinsIter $st]
    set p [$pit NextPin $st]
    while {$p != "NULL"} {
        lassign [::orcadai::pt $p GetOffsetHotSpot $st] hx hy
        lappend pins [list [::orcadai::cstr $p GetPinNumber] [::orcadai::cstr $p GetPinName] $hx $hy]
        set p [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    return $pins
}

# Where the body and the pins of a database part land for each rotation,
# relative to the placement point of eco.place_db. The symbol is placed on a
# free spot of the active page and removed again; nothing is kept.
proc ::mate::lib_pins {pn {rots {0 1}}} {
    lassign [::eco::ctx] st page
    set row [::orcadai::db_part $pn]
    lassign [::eco::pick_lib $row] lib sym
    ::orcadai::check_lib_part $lib $sym
    foreach r $rots { if {![regexp {^[0-3](h|v|hv)?$} $r]} { error "rotations are quarter turns 0, 1, 2 or 3, optionally followed by h (mirrored left-right) or v (top-bottom), got '$r'" } }
    set b [::orcadai::page_box $page]
    if {$b eq ""} { set b {970 720} }
    lassign $b W H
    set spot ""
    for {set y 200} {$y <= $H - 300 && $spot eq ""} {incr y 100} {
        for {set x 200} {$x <= $W - 300 && $spot eq ""} {incr x 100} {
            if {[::orcadai::occupied $page $st [expr {$x - 150}] [expr {$y - 150}] [expr {$x + 250}] [expr {$y + 250}]] eq ""} { set spot [list $x $y] }
        }
    }
    if {$spot eq ""} { error "no free 4 x 4 in area on this page for a trial placement; make an emptier page active" }
    lassign $spot x y
    set out {}
    foreach r $rots {
        set before [::orcadai::all_ids $page $st]
        set line ""
        set rc [catch {
            set id [::orcadai::place_part $page $st $lib $sym $x $y [string index $r 0]]
            foreach c [split [string range $r 1 end] ""] {
                UnSelectAll; SelectObjectById $id
                if {$c eq "v"} { MirrorVertical } else { MirrorHorizontal }
                UnSelectAll
            }
            set inst [::orcadai::inst_by_id $page $st $id]
            lassign [::orcadai::bbox_of $inst $st] b1 b2 b3 b4
            set pp {}
            foreach q [inst_pins $inst $st] {
                lassign $q num name hx hy
                set tag $num
                if {$name ne $num} { set tag "${num}(${name})" }
                lappend pp "$tag@[expr {$hx - $x}],[expr {$hy - $y}]"
            }
            set line "rot $r: body ([expr {$b1 - $x}],[expr {$b2 - $y}])..([expr {$b3 - $x}],[expr {$b4 - $y}]); pins [join $pp { }]"
            # 0.7.28: where its texts go (reference, value ... as placed), so parts
            # can be spaced for them
            set inst [::orcadai::inst_by_id $page $st $id]
            lassign [::orcadai::pt $inst GetLocation $st] lx ly
            set t1 1e9; set t2 1e9; set t3 -1e9; set t4 -1e9
            catch {
                set dit [$inst NewDisplayPropsIter $st]
                set dp [$dit NextProp $st]
                while {$dp != "NULL"} {
                    set shown 1; catch {set shown [$dp GetDisplayType $st]}
                    if {$shown != 0 && ![catch {::orcadai::dp_box $dp} tb]} {
                        lassign $tb q1 q2 q3 q4
                        if {$q1 != $q3 || $q2 != $q4} {
                            set t1 [expr {min($t1, $lx + min($q1,$q3) - $x)}]; set t3 [expr {max($t3, $lx + max($q1,$q3) - $x)}]
                            set t2 [expr {min($t2, $ly + min($q2,$q4) - $y)}]; set t4 [expr {max($t4, $ly + max($q2,$q4) - $y)}]
                        }
                    }
                    set dp [$dit NextProp $st]
                }
                catch {delete_DboDisplayPropsIter $dit}
            }
            if {$t1 < 1e8} {
                append line "; texts ([expr {int($t1)}],[expr {int($t2)}])..([expr {int($t3)}],[expr {int($t4)}]); keep-out with texts ([expr {int(min($t1,$b1-$x))}],[expr {int(min($t2,$b2-$y))}])..([expr {int(max($t3,$b3-$x))}],[expr {int(max($t4,$b4-$y))}])"
            }
        } e]
        set left [::orcadai::rollback $page $st $before]
        if {$rc} { error "trial placement of $pn (rot $r) failed: $e; nothing left on the page" }
        if {$left != 1} { append line "  \[removed $left objects\]" }
        lappend out $line
    }
    return "$pn -> symbol '$sym' in $lib\noffsets in database units (1/100 in) from the placement point of eco.place_db (pin@dx,dy):\n[join $out \n]\ntrial placements at ($x,$y) removed again; with eco.place_pin a part can be placed by one of its pins instead"
}

# ---------------------------------------------------------------- eco.place_pin

# Place an approved part so that its pin PIN (number or name) lands on (x,y),
# database units. The part is placed, measured and, when the pin is not on the
# point yet, taken off and placed again shifted.
proc ::mate::place_pin {pn pin x y {rot 0} {ref ""} {mirror 0} {lib ""}} {
    lassign [::eco::ctx] st page
    foreach v [list $x $y] { if {![string is integer -strict $v]} { error "X and Y are database units (integers, 1/100 in), got '$v'" } }
    if {$x % 10 || $y % 10} { error "($x,$y) is not on the 0.1 in grid" }
    set g [$page GetPhysicalGranularity]
    set before [::orcadai::all_ids $page $st]
    set ox $x
    set oy $y
    set res ""
    if {[catch {
        for {set try 0} {$try < 3} {incr try} {
            set res [::eco::place_db $pn [expr {$ox / double($g)}] [expr {$oy / double($g)}] $rot $lib $ref $mirror]
            if {![regexp {^OK (\S+) \(([^)]*)\) box (-?\d+ -?\d+ -?\d+ -?\d+) pins (.*?)(; .*)?$} $res -> r - bb pins]} { error "unexpected answer from place_db: $res" }
            set hit ""
            set names {}
            foreach q $pins {
                lassign $q num name hx hy
                lappend names $num
                if {$hit eq "" && ($num eq $pin || $name eq $pin)} { set hit [list $hx $hy] }
            }
            if {$hit eq ""} { error "$pn has no pin '$pin' (pins: [join $names { }])" }
            lassign $hit hx hy
            if {$hx == $x && $hy == $y} break
            ::orcadai::rollback $page $st $before
            set ox [expr {$ox + $x - $hx}]
            set oy [expr {$oy + $y - $hy}]
            set res ""
        }
        if {$res eq ""} { error "pin $pin did not land on ($x,$y) after 3 placements" }
    } e]} {
        ::orcadai::rollback $page $st $before
        error "NOT PLACED ($pn, pin $pin at $x,$y): $e"
    }
    return "$res; pin $pin on ($x,$y)"
}

# ------------------------------------------------- off-page stub across wires

# Like ::orcadai::plan_stub, but the straight stub may cross other wires at right
# angles in their middle (Capture does not join wires that only cross). Still
# refused: a wire end on the stub, the stub end on a wire, a wire running along
# the stub, a part body or pin, a symbol, a note. Returns
# {hx hy ex ey dx dy crossed} (crossed = number of wires crossed). 0.7.26.
proc ::mate::plan_stub_x {page st ref pinnum len} {
    if {![string is integer -strict $len] || $len < 10} { error "stub length must be an integer >= 10 database units" }
    lassign [::orcadai::find_pin $page $ref $pinnum $st] inst pin
    set cur [::orcadai::pin_net_now $page $st $ref $pinnum]
    if {$cur ne ""} { error "pin $ref.$pinnum is already on net '$cur'" }
    lassign [::orcadai::pin_geom $pin $st] hx hy dx dy
    set ex [expr {$hx + $dx * $len}]
    set ey [expr {$hy + $dy * $len}]
    ::orcadai::page_check $page $hx $hy $ex $ey "stub of $ref.$pinnum"
    set x1 [expr {min($hx + $dx, $ex)}]; set x2 [expr {max($hx + $dx, $ex)}]
    set y1 [expr {min($hy + $dy, $ey)}]; set y2 [expr {max($hy + $dy, $ey)}]
    set crossed 0
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    set hit ""
    while {$w != "NULL" && $hit eq ""} {
        lassign [::orcadai::pt $w GetStartPoint $st] a1 b1
        lassign [::orcadai::pt $w GetEndPoint $st] a2 b2
        if {[::orcadai::box_hit $x1 $y1 $x2 $y2 $a1 $b1 $a2 $b2]} {
            set wh [expr {$b1 == $b2}]
            set sh [expr {$dy == 0}]
            set ends [list [list $a1 $b1] [list $a2 $b2]]
            set endon 0
            foreach e $ends { lassign $e qx qy; if {$qx >= $x1 && $qx <= $x2 && $qy >= $y1 && $qy <= $y2} { set endon 1 } }
            if {$wh == $sh || $endon} {
                set hit "wire ($a1,$b1)-($a2,$b2) on net '[::orcadai::cstr $w GetNetName]'"
            } else {
                incr crossed
            }
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    # the stub end must not land in the middle of a wire either
    if {$hit eq ""} {
        foreach ww [::orcadai::page_wires $page $st] {
            lassign $ww id a1 b1 a2 b2
            if {($a1 == $a2 && $ex == $a1 && $ey >= min($b1,$b2) && $ey <= max($b1,$b2)) || ($b1 == $b2 && $ey == $b1 && $ex >= min($a1,$a2) && $ex <= max($a1,$a2))} { set hit "wire ($a1,$b1)-($a2,$b2) at the stub end"; break }
        }
    }
    if {$hit eq ""} {
        # everything but wires: occupied on a copy of the test with wires left out is not
        # available, so test parts, pins, symbols and notes here
        set it [$page NewPartInstsIter $st]
        set inst [$it NextPartInst $st]
        while {$inst != "NULL" && $hit eq ""} {
            set r [::orcadai::cstr $inst GetReference]
            lassign [::orcadai::bbox_of $inst $st] bx1 by1 bx2 by2
            if {[::orcadai::box_hit $x1 $y1 $x2 $y2 $bx1 $by1 $bx2 $by2]} { set hit "body of part $r" }
            set pit [$inst NewPinsIter $st]
            set p [$pit NextPin $st]
            while {$p != "NULL" && $hit eq ""} {
                lassign [::orcadai::pt $p GetOffsetHotSpot $st] px py
                lassign [::orcadai::pt $p GetOffsetStartPoint $st] qx qy
                if {!($r eq $ref && [::orcadai::cstr $p GetPinNumber] eq $pinnum) && [::orcadai::box_hit $x1 $y1 $x2 $y2 $px $py $qx $qy]} { set hit "pin $r.[::orcadai::cstr $p GetPinNumber]" }
                set p [$pit NextPin $st]
            }
            catch {delete_DboPartInstPinsIter $pit}
            set inst [$it NextPartInst $st]
        }
        catch {delete_DboPagePartInstsIter $it}
    }
    if {$hit eq ""} {
        foreach sy [::orcadai::symbols $page $st] {
            lassign [lindex $sy 5] bx1 by1 bx2 by2
            if {[::orcadai::box_hit $x1 $y1 $x2 $y2 $bx1 $by1 $bx2 $by2]} { set hit "[lindex $sy 0] symbol '[lindex $sy 1]'"; break }
        }
    }
    if {$hit eq ""} {
        foreach t [::orcadai::comment_texts $page $st] {
            lassign $t bx1 by1 bx2 by2 txt
            if {[::orcadai::box_hit $x1 $y1 $x2 $y2 $bx1 $by1 $bx2 $by2]} { set hit "note '[string range $txt 0 40]'"; break }
        }
    }
    if {$hit ne ""} { error "BLOCKED: stub ($hx,$hy)-($ex,$ey) would touch $hit" }
    return [list $hx $hy $ex $ey $dx $dy $crossed]
}

# ------------------------------------------------------------- ground shape

# capsym cell for a new ground symbol called $net: GND for GND itself, else
# GND_SIGNAL (when capsym has it), so SIO_AGND, GND_AUDIO and the like do not
# look like GND on the page. Only used when no symbol of that name exists yet;
# later ones are copies of the first. 0.7.26.
proc ::mate::ground_cell {net} {
    if {[string equal -nocase $net GND]} { return GND }
    if {[::orcadai::lib_has $::eco::capsym GND_SIGNAL]} { return GND_SIGNAL }
    return GND
}

# ------------------------------------------------------------- registration

namespace eval ::orcadai::srv {
    dict set tools open_design {1 3}
    dict set tools reload      {0 0}
}

# -------------------------------------------------------------------- move_part
# 0.7.27: move a part by (dx,dy) database units and keep every connection.
#   - wiring that belongs to the part alone (stubs, power / ground symbols,
#     off-page connectors and net names on them) moves with it unchanged;
#   - on a net shared with other parts, the leg from the pin to the first
#     branch point / other pin / symbol is taken off and the pin is routed
#     again to what is left of the net (or to the other pin of a two-pin net).
# Checked afterwards: every pin of the page in the same groups as before.

proc ::mate::page_wires {page st} {
    set out {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        lappend out [concat [$w GetId $st] [::orcadai::pt $w GetStartPoint $st] [::orcadai::pt $w GetEndPoint $st]]
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    return $out
}

# the object of a power symbol / off-page connector by id
proc ::mate::sym_obj {page st id} {
    foreach {newc next del} {
        NewGlobalsIter NextGlobal delete_DboPageGlobalsIter
        NewOffPageConnectorsIter NextOffPageConnector delete_DboPageOffPageConnectorsIter
    } {
        if {$newc eq "NewOffPageConnectorsIter"} { set it [$page $newc $st $::IterDefs_ALL] } else { set it [$page $newc $st] }
        set o [$it $next $st]
        while {$o != "NULL"} {
            if {[$o GetId $st] == $id} { catch {$del $it}; return $o }
            set o [$it $next $st]
        }
        catch {$del $it}
    }
    return ""
}

proc ::mate::norm_groups {groups old new} {
    set out {}
    foreach g $groups {
        set g2 {}
        foreach k $g { if {[string first $old $k] == 0} { set k "$new[string range $k [string length $old] end]" }; lappend g2 $k }
        lappend out [lsort $g2]
    }
    return [lsort $out]
}

# 1 if point (px,py) lies on segment (x1,y1)-(x2,y2), ends included
proc ::mate::on_seg {px py x1 y1 x2 y2} {
    return [expr {(($x1 == $x2 && $px == $x1) || ($y1 == $y2 && $py == $y1)) && $px >= min($x1,$x2) && $px <= max($x1,$x2) && $py >= min($y1,$y2) && $py <= max($y1,$y2)}]
}

# what a moved segment / point would join that it should not: "" when free
proc ::mate::move_clash {msegs mpts static spts} {
    foreach m $msegs {
        lassign $m ax1 ay1 ax2 ay2
        foreach s $static {
            lassign $s bx1 by1 bx2 by2
            foreach {px py} [list $ax1 $ay1 $ax2 $ay2] { if {[on_seg $px $py $bx1 $by1 $bx2 $by2]} { return "wire end ($px,$py) on the wire ($bx1,$by1)-($bx2,$by2)" } }
            foreach {px py} [list $bx1 $by1 $bx2 $by2] { if {[on_seg $px $py $ax1 $ay1 $ax2 $ay2]} { return "the wire ($bx1,$by1)-($bx2,$by2) ends on the moved wire ($ax1,$ay1)-($ax2,$ay2)" } }
        }
        foreach p $spts { lassign $p px py what; if {[on_seg $px $py $ax1 $ay1 $ax2 $ay2]} { return "$what at ($px,$py) on the moved wire ($ax1,$ay1)-($ax2,$ay2)" } }
    }
    foreach p $mpts {
        lassign $p px py what
        foreach s $static { lassign $s bx1 by1 bx2 by2; if {[on_seg $px $py $bx1 $by1 $bx2 $by2]} { return "$what at ($px,$py) on the wire ($bx1,$by1)-($bx2,$by2)" } }
        foreach q $spts { if {[lindex $q 0] == $px && [lindex $q 1] == $py} { return "$what at ($px,$py) on [lindex $q 2]" } }
    }
    return ""
}

# Capture does not redraw objects moved through the database until the page
# is shown again: show another page of the design and come back.
proc ::mate::refresh_page {page} {
    set ok 0
    catch {
        set here [::orcadai::cstr $page GetName]
        set sch [::orcadai::srv::schematic_of $here]
        lassign [::orcadai::pg_scan] design path schs pages
        foreach p $pages {
            if {[dict get $p name] eq $here} continue
            OPage [dict get $p schname] [dict get $p name]
            OPage $sch $here
            set ok 1
            break
        }
    }
    return $ok
}

proc ::mate::move_part {ref dx dy} {
    lassign [::eco::ctx] st page
    foreach v [list $dx $dy] { if {![string is integer -strict $v] || $v % 10} { error "dx dy are database units on the 0.1 in grid (multiples of 10)" } }
    if {$dx == 0 && $dy == 0} { return "nothing to do" }
    set inst [::orcadai::find_part $page $ref $st]
    set rname [::orcadai::cstr $inst GetReference]
    lassign [::orcadai::pt $inst GetLocation $st] ox oy
    set nx [expr {$ox + $dx}]; set ny [expr {$oy + $dy}]
    set mypins [::mate::inst_pins $inst $st]
    # destination: on the page, not on another part
    lassign [::orcadai::bbox_of $inst $st] bx1 by1 bx2 by2
    ::orcadai::page_check $page [expr {$bx1+$dx}] [expr {$by1+$dy}] [expr {$bx2+$dx}] [expr {$by2+$dy}] "part $rname"
    set myid [$inst GetId $st]
    set it [$page NewPartInstsIter $st]
    set o [$it NextPartInst $st]
    while {$o != "NULL"} {
        if {[$o GetId $st] != $myid} {
            lassign [::orcadai::bbox_of $o $st] qx1 qy1 qx2 qy2
            if {[::orcadai::box_hit [expr {$bx1+$dx}] [expr {$by1+$dy}] [expr {$bx2+$dx}] [expr {$by2+$dy}] $qx1 $qy1 $qx2 $qy2]} {
                set hit [::orcadai::cstr $o GetReference]
                catch {delete_DboPagePartInstsIter $it}
                error "SPOT TAKEN: $rname would land on $hit; nothing changed"
            }
        }
        set o [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}

    set wires [::mate::page_wires $page $st]
    set at [dict create]
    foreach w $wires {
        lassign $w id x1 y1 x2 y2
        dict lappend at "$x1,$y1" $id
        dict lappend at "$x2,$y2" $id
        set W($id) [list $x1 $y1 $x2 $y2]
    }
    set allp [::orcadai::all_pins $page $st]
    set mykey "$rname@$ox,$oy."
    set foreign [dict create]
    foreach p $allp {
        if {[string first $mykey [lindex $p 0]] == 0} continue
        set k [lindex $p 0]
        regsub {@-?\d+,-?\d+\.} $k . k2
        dict set foreign "[lindex $p 2],[lindex $p 3]" $k2
    }
    set syms [::orcadai::symbols $page $st]
    set symat [dict create]
    foreach s $syms { lassign [lindex $s 4] hx hy; dict lappend symat "$hx,$hy" $s }
    set mine [dict create]
    foreach p $mypins { dict set mine "[lindex $p 2],[lindex $p 3]" [lindex $p 0] }

    # connected wiring of each pin
    set done {}
    set rigid {}; set rsyms {}; set legs {}; set routes {}
    foreach p $mypins {
        lassign $p num nm hx hy
        if {[lsearch -exact $done "$hx,$hy"] >= 0} continue
        set comp {}; set pts [list "$hx,$hy"]; set seen [list "$hx,$hy"]; set shared 0
        while {[llength $pts]} {
            set q [lindex $pts 0]; set pts [lrange $pts 1 end]
            if {[dict exists $foreign $q]} { set shared 1 }
            if {[dict exists $mine $q]} { lappend done $q }
            if {![dict exists $at $q]} continue
            foreach id [dict get $at $q] {
                if {[lsearch -exact $comp $id] >= 0} continue
                lappend comp $id
                lassign $W($id) x1 y1 x2 y2
                foreach e [list "$x1,$y1" "$x2,$y2"] { if {[lsearch -exact $seen $e] < 0} { lappend seen $e; lappend pts $e } }
            }
        }
        if {!$shared} {
            set rigid [concat $rigid $comp]
            foreach e $seen { if {[dict exists $symat $e]} { foreach s [dict get $symat $e] { lappend rsyms $s } } }
            continue
        }
        # shared net: the leg of every own pin in it
        set legall {}
        foreach q $seen {
            if {![dict exists $mine $q]} continue
            set leg {}; set cur $q; set guard 0
            while {[incr guard] < 500} {
                set ws {}
                if {[dict exists $at $cur]} { foreach id [dict get $at $cur] { if {[lsearch -exact $leg $id] < 0 && [lsearch -exact $legall $id] < 0} { lappend ws $id } } }
                if {[llength $ws] != 1} break
                set id [lindex $ws 0]; lappend leg $id
                lassign $W($id) x1 y1 x2 y2
                set cur [expr {"$x1,$y1" eq $cur ? "$x2,$y2" : "$x1,$y1"}]
                if {[dict exists $foreign $cur] || [dict exists $symat $cur] || [dict exists $mine $cur]} break
                if {[llength [dict get $at $cur]] != 2} break
            }
            set legall [concat $legall $leg]
            lappend routes [list [dict get $mine $q] $cur $leg]
        }
        set rest {}
        foreach id $comp { if {[lsearch -exact $legall $id] < 0} { lappend rest $id } }
        set legs [concat $legs $legall]
        lappend shared_groups [list $rest $routes]
        set routes {}
    }
    # net names on the wires that are taken off
    set amap [dict create]
    foreach a [::fix::all_aliases $page $st] { dict lappend amap [lindex $a 4] [list [lindex $a 1] [lindex $a 2]] }

    # nothing that moves may land on wiring that stays
    set off0 [lsort -unique [concat $rigid $legs]]
    set static {}
    foreach w $wires { if {[lsearch -exact $off0 [lindex $w 0]] < 0} { lappend static [lrange $w 1 4] } }
    set msegs {}
    foreach id $rigid { lassign $W($id) x1 y1 x2 y2; lappend msegs [list [expr {$x1+$dx}] [expr {$y1+$dy}] [expr {$x2+$dx}] [expr {$y2+$dy}]] }
    set mpts {}
    foreach p $mypins { lappend mpts [list [expr {[lindex $p 2]+$dx}] [expr {[lindex $p 3]+$dy}] "pin [lindex $p 0]"] }
    foreach sy $rsyms { lassign [lindex $sy 4] hx hy; lappend mpts [list [expr {$hx+$dx}] [expr {$hy+$dy}] "[lindex $sy 0] [lindex $sy 1]"] }
    set spts {}
    dict for {k v} $foreign { lassign [split $k ,] px py; lappend spts [list $px $py "pin $v"] }
    set rids {}
    foreach sy $rsyms { lappend rids [lindex $sy 2] }
    foreach sy $syms { if {[lsearch -exact $rids [lindex $sy 2]] < 0} { lassign [lindex $sy 4] px py; lappend spts [list $px $py "[lindex $sy 0] [lindex $sy 1]"] } }
    set clash [::mate::move_clash $msegs $mpts $static $spts]
    if {$clash ne ""} { error "SPOT TAKEN: after the move $clash; nothing changed" }
    set before_groups [::orcadai::pin_groups $allp]
    set before_ids [::orcadai::all_ids $page $st]
    # 1. take off the wires that move or are drawn again
    set off [lsort -unique [concat $rigid $legs]]
    set offalias {}
    foreach id $off { if {[dict exists $amap $id]} { foreach a [dict get $amap $id] { lappend offalias [list $id {*}$a] } } }
    ::orcadai::delete_ids $off
    # 2. the part
    if {[catch {
        $inst SetLocation [DboTclHelper_sMakeCPoint $nx $ny]
        catch {$inst MarkModified}
    } msg]} {
        set restore {}
        foreach id $off { lappend restore $W($id) }
        ::orcadai::draw_segments $page $restore
        error "the part could not be moved ($msg); its wires were drawn again, net names on them are gone: $offalias"
    }
    set inst [::orcadai::find_part $page $rname $st]
    set moved [::mate::inst_pins $inst $st]
    foreach p $mypins q $moved {
        if {[lindex $q 2] != [lindex $p 2] + $dx || [lindex $q 3] != [lindex $p 3] + $dy} { error "VERIFY FAILED: pin [lindex $p 0] of $rname is at ([lindex $q 2],[lindex $q 3]), expected ([expr {[lindex $p 2]+$dx}],[expr {[lindex $p 3]+$dy}]); the design is not as before: reopen it without saving" }
    }
    # 3. its own symbols
    set notes {}
    foreach s $rsyms {
        set obj [::mate::sym_obj $page $st [lindex $s 2]]
        lassign [lindex $s 3] lx ly
        if {$obj eq "" || [catch {$obj SetLocation [DboTclHelper_sMakeCPoint [expr {$lx+$dx}] [expr {$ly+$dy}]]; catch {$obj MarkModified}} m]} {
            lappend notes "symbol [lindex $s 1] not moved: $m"
        }
    }
    # 4. its own wires, net names on them
    set segs {}
    foreach id $rigid { lassign $W($id) x1 y1 x2 y2; lappend segs [list [expr {$x1+$dx}] [expr {$y1+$dy}] [expr {$x2+$dx}] [expr {$y2+$dy}]] }
    ::orcadai::draw_segments $page $segs
    foreach a $offalias {
        lassign $a id name loc
        if {[lsearch -exact $rigid $id] < 0} continue
        lassign $loc lx ly
        UnSelectAll
        PlaceNetAlias [::orcadai::uu $page [expr {$lx+$dx}]] [::orcadai::uu $page [expr {$ly+$dy}]] $name
        UnSelectAll
    }
    # 5. shared nets: each own pin routed again
    set rerouted 0
    if {[info exists shared_groups]} {
        foreach g $shared_groups {
            lassign $g rest routes
            set rsegs {}
            foreach id $rest { lappend rsegs $W($id) }
            foreach r $routes {
                lassign $r num end leg
                if {[llength $rsegs]} {
                    set new [::orcadai::route_to_net $rname $num $rsegs]
                } elseif {[dict exists $foreign $end]} {
                    lassign [::orcadai::split_pin [dict get $foreign $end]] fr fp
                    set new [::orcadai::route_pins $rname $num $fr $fp]
                } else {
                    lappend notes "pin $num: nothing left to join to"
                    continue
                }
                set rsegs [concat $rsegs $new]
                incr rerouted
                foreach a $offalias {
                    lassign $a id name
                    if {[lsearch -exact $leg $id] >= 0} { catch {::orcadai::label_net $new $name} }
                }
            }
        }
    }
    catch {$page MarkModified}
    set after_groups [::mate::norm_groups [::orcadai::pin_groups [::orcadai::all_pins $page $st]] "$rname@$nx,$ny." "$rname@$ox,$oy."]
    if {$after_groups ne $before_groups} {
        error "VERIFY FAILED: connections changed after moving $rname; reopen the design without saving (snapshot before the move)"
    }
    ::mate::refresh_page $page
    set r "OK moved $rname by ($dx,$dy) to ($nx,$ny): [llength $rigid] own wire(s) and [llength $rsyms] symbol(s) moved with it, $rerouted pin(s) routed again on shared nets; connections unchanged"
    if {[llength $notes]} { append r "\nNOTE: [join $notes {; }]" }
    return $r
}


# ------------------------------------------------------------------ rail legs
# 0.7.27: a power / ground symbol sitting on the end of a horizontal wire has its
# bar or arrow on the wire. page.rail_legs moves such a symbol down (ground) or up
# (power) by 0.2 in (0.3 / 0.4 when that is taken) and joins it with a short
# vertical wire, as connect_pin_to_net now draws it. report lists, apply changes.

# "" when nothing but the objects in skip touches the box
proc ::mate::region_free {page st x1 y1 x2 y2 skip} {
    foreach w [::mate::page_wires $page $st] {
        lassign $w id wx1 wy1 wx2 wy2
        if {[lsearch -exact $skip $id] >= 0} continue
        if {[::orcadai::box_hit $x1 $y1 $x2 $y2 $wx1 $wy1 $wx2 $wy2]} { return "wire ($wx1,$wy1)-($wx2,$wy2)" }
    }
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    set hit ""
    while {$inst != "NULL" && $hit eq ""} {
        lassign [::orcadai::bbox_of $inst $st] bx1 by1 bx2 by2
        if {[::orcadai::box_hit $x1 $y1 $x2 $y2 $bx1 $by1 $bx2 $by2]} { set hit "part [::orcadai::cstr $inst GetReference]" }
        foreach p [::mate::inst_pins $inst $st] { if {$hit eq "" && [::orcadai::box_hit $x1 $y1 $x2 $y2 [lindex $p 2] [lindex $p 3] [lindex $p 2] [lindex $p 3]]} { set hit "pin [::orcadai::cstr $inst GetReference].[lindex $p 0]" } }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {$hit ne ""} { return $hit }
    foreach s [::orcadai::symbols $page $st] {
        if {[lsearch -exact $skip [lindex $s 2]] >= 0} continue
        lassign [lindex $s 5] bx1 by1 bx2 by2
        if {[::orcadai::box_hit $x1 $y1 $x2 $y2 $bx1 $by1 $bx2 $by2]} { return "[lindex $s 0] [lindex $s 1]" }
    }
    return ""
}

proc ::mate::rail_legs {{mode report}} {
    if {$mode ni {report apply}} { error "mode is report or apply" }
    lassign [::eco::ctx] st page
    set pinpts {}
    foreach p [::orcadai::all_pins $page $st] { lappend pinpts "[lindex $p 2],[lindex $p 3]" }
    set wires [::mate::page_wires $page $st]
    set todo {}
    set out {}
    foreach s [::orcadai::symbols $page $st] {
        if {[lindex $s 0] ne "global"} continue
        lassign [lindex $s 4] hx hy
        lassign [lindex $s 5] bx1 by1 bx2 by2
        if {[lsearch -exact $pinpts "$hx,$hy"] >= 0} continue
        set at {}
        foreach w $wires {
            lassign $w id x1 y1 x2 y2
            if {($x1 == $hx && $y1 == $hy) || ($x2 == $hx && $y2 == $hy)} { lappend at $w }
        }
        # which way the symbol points: its body below (ground) or above (power) the point
        if {$by1 >= $hy - 2} { set sgn 1 } elseif {$by2 <= $hy + 2} { set sgn -1 } else { continue }
        # 0.7.30: one horizontal wire ends at the point; on an L corner a vertical
        # wire may end there too, if it leaves on the side away from the body
        set hz {}; set bad 0
        foreach w $at {
            lassign $w -> a1 b1 a2 b2
            if {$b1 == $b2} { lappend hz $w; continue }
            set far [expr {$b1 == $hy ? $b2 : $b1}]
            if {($far - $hy) * $sgn > 0} { set bad 1 }
        }
        if {$bad || [llength $hz] != 1 || [llength $at] > 2} continue
        lassign [lindex $hz 0] wid x1 y1 x2 y2
        set leg ""
        set why ""
        foreach v {20 30 40} {
            set ny [expr {$hy + $sgn * $v}]
            set ry1 [expr {min($hy + $sgn * 2, $ny + ($sgn > 0 ? $by2 - $hy : $by1 - $hy))}]
            set ry2 [expr {max($hy + $sgn * 2, $ny + ($sgn > 0 ? $by2 - $hy : $by1 - $hy))}]
            set why [::mate::region_free $page $st [expr {min($bx1,$hx-2)}] $ry1 [expr {max($bx2,$hx+2)}] $ry2 [list $wid [lindex $s 2]]]
            if {$why eq ""} { set leg $v; break }
        }
        set name [lindex $s 1]
        if {$leg eq ""} { lappend out "  $name at ($hx,$hy): no room for a leg ($why)"; continue }
        lappend out "  $name at ($hx,$hy) on the wire ($x1,$y1)-($x2,$y2): [expr {$sgn > 0 ? "down" : "up"}] $leg"
        lappend todo [list [lindex $s 2] $hx $hy [expr {$sgn * $leg}] [lindex $s 3] $name]
    }
    if {$mode eq "report" || ![llength $todo]} {
        return "page.rail_legs $mode: [llength $todo] symbol(s) on the end of a horizontal wire[expr {[llength $out] ? "\n[join $out \n]" : ""}]"
    }
    set before [::orcadai::pin_groups [::orcadai::all_pins $page $st]]
    set done 0
    set notes {}
    foreach t $todo {
        lassign $t id hx hy d loc name
        set obj [::mate::sym_obj $page $st $id]
        if {$obj eq ""} { lappend notes "$name at ($hx,$hy): symbol not found again"; continue }
        lassign $loc lx ly
        $obj SetLocation [DboTclHelper_sMakeCPoint $lx [expr {$ly + $d}]]
        catch {$obj MarkModified}
        UnSelectAll
        PlaceWire [::orcadai::uu $page $hx] [::orcadai::uu $page $hy] [::orcadai::uu $page $hx] [::orcadai::uu $page [expr {$hy + $d}]]
        UnSelectAll
        incr done
    }
    catch {$page MarkModified}
    set after [::orcadai::pin_groups [::orcadai::all_pins $page $st]]
    if {$after ne $before} { error "VERIFY FAILED: connections changed after moving the symbols; reopen the design without saving" }
    ::mate::refresh_page $page
    return "page.rail_legs apply: $done symbol(s) moved off the wire and joined with a leg; connections unchanged\n[join $out \n][expr {[llength $notes] ? "\nNOTE: [join $notes {; }]" : ""}]"
}


# ---------------------------------------------------------------- title blocks
# 0.7.27: the company title block on every page. Capture places a title block
# from a library only through its dialog, so it is copied from a page of a
# design that has it (page.titleblock_copy on that page, active) and pasted on
# the pages of the design being drawn (page.titleblock_set, edits only there).

proc ::mate::tb_desc {tb st} {
    set p [::orcadai::pg_props $tb]
    set keep {}
    dict for {k v} $p { if {![regexp {^(Source |Location |Color$|ID$|Implementation)} $k]} { lappend keep "$k=$v" } }
    return "[::orcadai::cstr $tb GetName] from [file tail [::orcadai::cstr $tb GetSourceLibName]] at ([join [::orcadai::pt $tb GetLocation $st] ,]) box ([join [::orcadai::bbox_of $tb $st] ,]); texts: [join $keep {; }]"
}

# title blocks of the active page (read only; any design)
proc ::mate::tb_info {} {
    set st [DboState]
    set page [GetActivePage]
    if {$page eq "" || $page eq "NULL"} { error "no page is active" }
    set d [::orcadai::design_path $page]
    set out "page '[::orcadai::cstr $page GetName]' of $d, size [::orcadai::cstr $page GetSizeName]"
    set tbs [::orcadai::pg_tbs $page $st]
    if {![llength $tbs]} { return "$out: no title block" }
    foreach tb $tbs { append out "\n  [::mate::tb_desc $tb $st]" }
    return $out
}

# copy the title block of the active page (any design; nothing is changed)
proc ::mate::tb_copy {} {
    variable tbclip
    set st [DboState]
    set page [GetActivePage]
    if {$page eq "" || $page eq "NULL"} { error "no page is active" }
    set tbs [::orcadai::pg_tbs $page $st]
    if {[llength $tbs] != 1} { error "the active page has [llength $tbs] title blocks; copy from a page with exactly one" }
    set tb [lindex $tbs 0]
    UnSelectAll
    SelectObjectById [$tb GetId $st]
    Copy
    UnSelectAll
    set tbclip [dict create name [::orcadai::cstr $tb GetName] lib [::orcadai::cstr $tb GetSourceLibName] \
        loc [::orcadai::pt $tb GetLocation $st] props [::orcadai::pg_props $tb] \
        from "[::orcadai::design_path $page] / [::orcadai::cstr $page GetName]" size [::orcadai::cstr $page GetSizeName] \
        w [$page GetPageWidth] h [$page GetPageHeight]]
    return "copied title block [dict get $tbclip name] ([file tail [dict get $tbclip lib]]) at ([join [dict get $tbclip loc] ,]) from [dict get $tbclip from], page size [dict get $tbclip size]\nnow make a page of the design to change active and run page.titleblock_set"
}

# replace the title block of pages of the active design by the copied one
#   pages: 'NAME NAME ...' or all;  texts: keep (the page's own texts, default) | copy | blank
#   size: keep (the page's own size; the block keeps its distance from the
#   lower right corner) | copy (the source page's size) | A B C D E
proc ::mate::tb_set {{pages all} {texts keep} {size keep}} {
    variable tbclip
    if {![info exists tbclip]} { error "nothing copied: run page.titleblock_copy on a page that has the company title block first" }
    if {$texts ni {keep copy blank}} { error "texts is keep, copy or blank" }
    set sizes {A {11000 8500} B {17000 11000} C {22000 17000} D {34000 22000} E {44000 34000}}
    if {$size ni {keep copy} && ![dict exists $sizes $size]} { error "size is keep, copy or one of A B C D E" }
    lassign [::eco::ctx] st page0
    set here [::orcadai::cstr $page0 GetName]
    set sch0 [::orcadai::srv::schematic_of $here]
    lassign [::orcadai::pg_scan] design path schs plist
    set want [dict get $tbclip name]
    set tloc [dict get $tbclip loc]
    set out {}
    foreach p $plist {
        set name [dict get $p name]
        if {$pages ne "all" && [lsearch -exact $pages $name] < 0} continue
        set sch [dict get $p schname]
        OPage $sch $name
        set pg [GetActivePage]
        set old [::orcadai::pg_tbs $pg $st]
        set oldp [dict create]
        if {[llength $old]} { set oldp [::orcadai::pg_props [lindex $old 0]] }
        # page size: the source page's, a standard one, or the page's own
        set nw ""
        if {$size eq "copy"} { set nw [dict get $tbclip w]; set nh [dict get $tbclip h]; set nn [dict get $tbclip size] }
        if {[dict exists $sizes $size]} { lassign [dict get $sizes $size] nw nh; set nn $size }
        if {$nw ne "" && ([$pg GetPageWidth] != $nw || [$pg GetPageHeight] != $nh)} {
            catch {$pg SetPageSizeInfo $nw $nh [$pg GetPinToPin] [$pg GetIsMetric]}
            catch {$pg SetSizeName [DboTclHelper_sMakeCString $nn]}
        }
        # the block keeps its distance from the lower right corner of the page
        set g [$pg GetPhysicalGranularity]
        set dxr [expr {round(([$pg GetPageWidth] - [dict get $tbclip w]) * $g / 1000.0)}]
        set dyr [expr {round(([$pg GetPageHeight] - [dict get $tbclip h]) * $g / 1000.0)}]
        set tloc [list [expr {[lindex [dict get $tbclip loc] 0] + $dxr}] [expr {[lindex [dict get $tbclip loc] 1] + $dyr}]]
        foreach tb $old { UnSelectAll; SelectObjectById [$tb GetId $st]; Delete }
        UnSelectAll
        Paste [::orcadai::uu $pg [lindex $tloc 0]] [::orcadai::uu $pg [lindex $tloc 1]]
        UnSelectAll
        set pg [GetActivePage]
        set have [::orcadai::pg_tbs $pg $st]
        if {[llength $have] != 1 || [::orcadai::cstr [lindex $have 0] GetName] ne $want} {
            lappend out "  $name: FAILED, the page has [llength $have] title block(s) [join [lmap t $have {::orcadai::cstr $t GetName}] ,]"
            continue
        }
        set tb [lindex $have 0]
        set loc [::orcadai::pt $tb GetLocation $st]
        if {$loc ne $tloc} {
            catch {$tb Move [DboTclHelper_sMakeCPoint [expr {[lindex $tloc 0] - [lindex $loc 0]}] [expr {[lindex $tloc 1] - [lindex $loc 1]}]]}
            set loc [::orcadai::pt $tb GetLocation $st]
        }
        # texts: the page's own (title, numbers ...) where the new block has the same field
        set np [::orcadai::pg_props $tb]
        set notes {}
        dict for {k v} $np {
            if {[regexp {^(Source |Location |Color$|ID$|Name$|Implementation|Page Count$|Page Number$|Page Size$|Design |Schematic |Create Date|Modify Date)} $k]} continue
            set nv $v
            if {$texts eq "blank"} { set nv "" } elseif {$texts eq "keep"} { if {[dict exists $oldp $k]} { set nv [dict get $oldp $k] } else { set nv "" } }
            if {$nv ne $v} { catch {::orcadai::set_prop $tb $k $nv}; lappend notes "$k='$nv'" }
        }
        foreach k {{Page Number} {Page Count}} { if {[dict exists $oldp $k] && [dict exists $np $k]} { catch {::orcadai::set_prop $tb $k [dict get $oldp $k]} } }
        catch {$pg MarkModified}
        lappend out "  $name: $want at ([join $loc ,]), page [::orcadai::cstr $pg GetSizeName] [expr {[$pg GetPageWidth]/1000.0}] x [expr {[$pg GetPageHeight]/1000.0}] in[expr {$loc ne $tloc ? " (wanted [join $tloc ,])" : ""}][expr {[llength $notes] ? "; texts set: [join $notes {, }]" : ""}]"
    }
    OPage $sch0 $here
    return "page.titleblock_set: title block [dict get $tbclip name] from [dict get $tbclip from]\n[join $out \n]\nrun check_page_numbers / renumber_pages afterwards for Page Number and Page Count"
}

# write one text of the title block on pages of the active design (field must exist)
proc ::mate::tb_text {field value {pages all}} {
    lassign [::eco::ctx] st page0
    lassign [::orcadai::pg_scan] design path schs plist
    set out {}
    foreach p $plist {
        set name [dict get $p name]
        if {$pages ne "all" && [lsearch -exact $pages $name] < 0} continue
        set tbs [dict get $p tbs]
        if {![llength $tbs]} { lappend out "  $name: no title block"; continue }
        foreach tb $tbs {
            if {![dict exists [::orcadai::pg_props $tb] $field]} { lappend out "  $name: [::orcadai::cstr $tb GetName] has no field '$field'"; continue }
            ::orcadai::set_prop $tb $field $value
            set got [::orcadai::prop $tb $field]
            lappend out "  $name: $field='$got'[expr {$got ne $value ? " (wanted '$value')" : ""}]"
        }
        catch {[dict get $p pg] MarkModified}
    }
    ::mate::refresh_page $page0
    return "page.titleblock_text $field:\n[join $out \n]"
}

# 0.7.28: whether many part numbers can be placed, one line each (read only)
proc ::mate::lib_check_list {pns} {
    set out {}
    set n 0
    foreach pn $pns {
        if {[catch {set row [::orcadai::db_part $pn]}]} { lappend out "$pn NOT_APPROVED"; continue }
        lassign [::eco::pick_lib $row] lib sym
        if {![file exists $lib]} { lappend out "$pn LIB_MISSING [file tail $lib] $sym"; continue }
        if {[catch {::orcadai::check_lib_part $lib $sym} e]} { lappend out "$pn NO_SYMBOL [file tail $lib] $sym: [string range $e 0 80]"; continue }
        incr n
    }
    return "[llength $pns] part number(s): $n placeable, [llength $out] not\n[join $out \n]"
}

# ------------------------------------------------------------- parts by copy
# 0.7.28: parts whose library is not reachable or whose part number is not in
# the approved cache cannot be placed from the database. They are copied as
# parts only (symbol and properties, no wires) from a page of another open
# design: parts.copy on that design (active: click its tab), parts.paste on
# the design being drawn.

proc ::mate::page_of_active_design {pagename} {
    set st [DboState]
    set sch [::orcadai::srv::schematic_of $pagename]
    if {$sch eq ""} { error "the active design has no page '$pagename'" }
    OPage $sch $pagename
    return [GetActivePage]
}

proc ::mate::parts_copy {pagename refs} {
    variable pclip
    set st [DboState]
    set page [::mate::page_of_active_design $pagename]
    set ids {}
    set info {}
    foreach r $refs {
        set n 0
        set it [$page NewPartInstsIter $st]
        set i [$it NextPartInst $st]
        while {$i != "NULL"} {
            if {[::orcadai::cstr $i GetReference] eq $r} { lappend ids [$i GetId $st]; incr n }
            set i [$it NextPartInst $st]
        }
        catch {delete_DboPagePartInstsIter $it}
        if {$n == 0} { error "no part $r on page $pagename" }
        lappend info "$r x$n"
    }
    UnSelectAll
    foreach id $ids { SelectObjectById $id }
    Copy
    UnSelectAll
    set pclip [dict create refs $refs count [llength $ids] from "[::orcadai::design_path $page] / $pagename"]
    return "copied [llength $ids] part instance(s) from $pagename: [join $info {, }]\nnow make a page of the design to change active and run parts.paste"
}

# places: list of {REF PIN X Y}: pin PIN of REF lands on X,Y (PIN - = the part's location)
proc ::mate::parts_paste {places} {
    variable pclip
    if {![info exists pclip]} { error "nothing copied: run parts.copy first" }
    lassign [::eco::ctx] st page
    set before [::orcadai::part_ids $page $st]
    set allb [::orcadai::all_ids $page $st]
    set tbb {}
    foreach tb [::orcadai::pg_tbs $page $st] { lappend tbb [$tb GetId $st] }
    lassign [::orcadai::page_box $page] W H
    UnSelectAll
    Paste [::orcadai::uu $page 100] [::orcadai::uu $page 100]
    UnSelectAll
    # the clipboard may hold something else (a title block, wires ...): only parts stay
    set junk {}
    foreach tb [::orcadai::pg_tbs $page $st] { if {[lsearch -exact $tbb [$tb GetId $st]] < 0} { lappend junk [$tb GetId $st] } }
    set pids [::orcadai::part_ids $page $st]
    foreach id [::orcadai::all_ids $page $st] { if {[lsearch -exact $allb $id] < 0 && [lsearch -exact $pids $id] < 0} { lappend junk $id } }
    if {[llength $junk]} { ::orcadai::delete_ids $junk }
    set new {}
    set it [$page NewPartInstsIter $st]
    set i [$it NextPartInst $st]
    while {$i != "NULL"} {
        if {[lsearch -exact $before [$i GetId $st]] < 0} { lappend new $i }
        set i [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    set got [llength $new]
    if {$got != [dict get $pclip count]} {
        set out "WARNING: pasted $got part(s), copied [dict get $pclip count]"
    } else { set out "pasted $got part(s) from [dict get $pclip from]" }
    foreach pl $places {
        lassign $pl ref pin x y
        set inst ""
        foreach i $new { if {[::orcadai::cstr $i GetReference] eq $ref} { set inst $i } }
        if {$inst eq ""} { append out "\n  $ref: not among the pasted parts ([join [lmap i $new {::orcadai::cstr $i GetReference}] ,])"; continue }
        lassign [::orcadai::pt $inst GetLocation $st] lx ly
        if {$pin eq "-"} { set ox 0; set oy 0 } else {
            set hit ""
            foreach p [::mate::inst_pins $inst $st] { if {[lindex $p 0] eq $pin || [lindex $p 1] eq $pin} { set hit $p } }
            if {$hit eq ""} { append out "\n  $ref: no pin $pin"; continue }
            set ox [expr {[lindex $hit 2] - $lx}]; set oy [expr {[lindex $hit 3] - $ly}]
        }
        $inst SetLocation [DboTclHelper_sMakeCPoint [expr {$x - $ox}] [expr {$y - $oy}]]
        catch {$inst MarkModified}
    }
    catch {$page MarkModified}
    ::mate::refresh_page $page
    lassign [::eco::ctx] st page
    set it [$page NewPartInstsIter $st]
    set i [$it NextPartInst $st]
    set ids {}
    foreach n $new { lappend ids [$n GetId $st] }
    while {$i != "NULL"} {
        if {[lsearch -exact $before [$i GetId $st]] < 0} {
            set pins {}
            foreach p [::mate::inst_pins $i $st] { lappend pins "[lindex $p 0]([lindex $p 1])@[lindex $p 2],[lindex $p 3]" }
            append out "\n  [::orcadai::cstr $i GetReference] [::orcadai::prop $i Part_Number] '[::orcadai::cstr $i GetPartValue]' box ([join [::orcadai::bbox_of $i $st] ,]) pins [join $pins { }]"
        }
        set i [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    return $out
}

# 0.7.28: a power / ground symbol on a net whose pins are already wired: a short
# leg goes down (ground) or up (power) from the free point of the net's wires
# nearest to REF.PIN, and the symbol is put on its end.
proc ::mate::net_rail {ref pin name} {
    lassign [::eco::ctx] st page
    set gnd [::fix::is_gnd $name]
    set sgn [expr {$gnd ? 1 : -1}]
    set n [::orcadai::pin_number $page $ref $pin $st]
    lassign [::orcadai::find_pin $page $ref $n $st] inst p
    lassign [::orcadai::pin_geom $p $st] hx hy
    set wires [::mate::page_wires $page $st]
    set at [dict create]
    foreach w $wires { lassign $w id x1 y1 x2 y2; set W($id) [list $x1 $y1 $x2 $y2]; dict lappend at "$x1,$y1" $id; dict lappend at "$x2,$y2" $id }
    if {![dict exists $at "$hx,$hy"]} { error "$ref.$pin has no wire; use connect_pin_to_net" }
    set comp {}; set todo [list "$hx,$hy"]; set seen [list "$hx,$hy"]
    while {[llength $todo]} {
        set q [lindex $todo 0]; set todo [lrange $todo 1 end]
        if {![dict exists $at $q]} continue
        foreach id [dict get $at $q] {
            if {[lsearch -exact $comp $id] >= 0} continue
            lappend comp $id
            lassign $W($id) x1 y1 x2 y2
            foreach e [list "$x1,$y1" "$x2,$y2"] { if {[lsearch -exact $seen $e] < 0} { lappend seen $e; lappend todo $e } }
        }
    }
    set pinpts {}
    foreach q [::orcadai::all_pins $page $st] { lappend pinpts "[lindex $q 2],[lindex $q 3]" }
    set cands {}
    foreach id $comp {
        lassign $W($id) x1 y1 x2 y2
        if {$y1 == $y2} {
            for {set x [expr {min($x1,$x2)}]} {$x <= max($x1,$x2)} {incr x 10} { lappend cands [list $x $y1] }
        } else {
            for {set y [expr {min($y1,$y2)}]} {$y <= max($y1,$y2)} {incr y 10} { lappend cands [list $x1 $y] }
        }
    }
    set best ""
    set bd 1e9
    foreach c [lsort -unique $cands] {
        lassign $c cx cy
        if {[lsearch -exact $pinpts "$cx,$cy"] >= 0} continue
        foreach leg {20 30 40} {
            set ey [expr {$cy + $sgn * $leg}]
            set ya [expr {min($cy + $sgn * 2, $ey + $sgn * 16)}]
            set yb [expr {max($cy + $sgn * 2, $ey + $sgn * 16)}]
            if {[::mate::region_free $page $st [expr {$cx - 12}] $ya [expr {$cx + 12}] $yb {}] ne ""} continue
            set d [expr {abs($cx - $hx) + abs($cy - $hy) + $leg}]
            if {$d < $bd} { set bd $d; set best [list $cx $cy $ey] }
            break
        }
    }
    if {$best eq ""} { error "BLOCKED: no free point on the wires of $ref.$pin for a $name symbol" }
    lassign $best cx cy ey
    UnSelectAll
    PlaceWire [::orcadai::uu $page $cx] [::orcadai::uu $page $cy] [::orcadai::uu $page $cx] [::orcadai::uu $page $ey]
    UnSelectAll
    if {$gnd} { set r [::fix::gnd $cx $ey $name] } else { set r [::fix::power $cx $ey $name] }
    set got [::orcadai::netname [lindex [::orcadai::find_pin $page $ref $n $st] 1] $st]
    if {![string equal -nocase $got $name]} { error "VERIFY FAILED: $ref.$pin is on '$got' after placing $name at ($cx,$ey); Undo in Capture" }
    return "OK $name on the net of $ref.$pin: leg ($cx,$cy)-($cx,$ey); [lindex [split $r \n] 0]"
}

# 0.7.28: swap the references of two parts on the active page (same part
# number and value only: drawn on each other's place, nothing else changes)
proc ::mate::swap_refs {a b} {
    lassign [::eco::ctx] st page
    set ia [::orcadai::find_part $page $a $st]
    set ib [::orcadai::find_part $page $b $st]
    foreach k {Part_Number} {
        if {[::orcadai::prop $ia $k] ne [::orcadai::prop $ib $k]} { error "$a and $b have different $k ([::orcadai::prop $ia $k] / [::orcadai::prop $ib $k]); not swapped" }
    }
    if {[::orcadai::cstr $ia GetPartValue] ne [::orcadai::cstr $ib GetPartValue]} { error "$a and $b have different values; not swapped" }
    set tmp "${a}_SWAPTMP"
    ::orcadai::set_prop $ia "Part Reference" $tmp
    ::orcadai::set_prop [::orcadai::find_part $page $b $st] "Part Reference" $a
    ::orcadai::set_prop [::orcadai::find_part $page $tmp $st] "Part Reference" $b
    catch {$page MarkModified}
    ::mate::refresh_page $page
    lassign [::eco::ctx] st page
    set la [::orcadai::pt [::orcadai::find_part $page $a $st] GetLocation $st]
    set lb [::orcadai::pt [::orcadai::find_part $page $b $st] GetLocation $st]
    return "OK swapped $a and $b: $a now at ([join $la ,]), $b at ([join $lb ,])"
}

# ------------------------------------------------------------ text overlaps
# 0.7.28: texts drawn on top of other things. Every displayed text is a box:
# part reference / value / other shown properties (their own boxes, relative
# to the part), net names, and power / ground / off-page symbols with their
# names (one box each). Reported: text on text of another owner, text on the
# body of another part, a wire running through a text (not the net name's own
# wire). Boxes are shrunk by 1 unit so texts that only touch are not reported.

proc ::mate::abs_box {obj} {
    set b [::orcadai::full_box $obj]
    return $b
}

proc ::mate::text_items {page st} {
    set out {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set ref [::orcadai::cstr $inst GetReference]
        lassign [::orcadai::pt $inst GetLocation $st] lx ly
        if {![catch {set dit [$inst NewDisplayPropsIter $st]}]} {
            set dp [$dit NextProp $st]
            while {$dp != "NULL"} {
                set shown 1
                catch {set shown [$dp GetDisplayType $st]}
                set nm [::orcadai::cstr $dp GetName]
                if {$shown != 0 && ![catch {::orcadai::dp_box $dp} b]} {
                    lassign $b x1 y1 x2 y2
                    if {$x1 != $x2 || $y1 != $y2} {
                        set txt [expr {$nm eq "Part Reference" ? $ref : ($nm eq "Value" ? [::orcadai::cstr $inst GetPartValue] : [::orcadai::prop $inst $nm])}]
                        lappend out [list [expr {$lx + min($x1,$x2)}] [expr {$ly + min($y1,$y2)}] [expr {$lx + max($x1,$x2)}] [expr {$ly + max($y1,$y2)}] part $ref "$ref $nm '$txt'" ""]
                    }
                }
                set dp [$dit NextProp $st]
            }
            catch {delete_DboDisplayPropsIter $dit}
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    foreach a [::fix::all_aliases $page $st] {
        lassign $a obj name loc id wid
        set b [::orcadai::full_box $obj]
        if {$b eq ""} continue
        lassign $b x1 y1 x2 y2
        lassign $loc ax ay
        # some builds give the box relative to the name's location
        if {!($ax >= min($x1,$x2) - 30 && $ax <= max($x1,$x2) + 30 && $ay >= min($y1,$y2) - 30 && $ay <= max($y1,$y2) + 30)} {
            set x1 [expr {$x1 + $ax}]; set x2 [expr {$x2 + $ax}]; set y1 [expr {$y1 + $ay}]; set y2 [expr {$y2 + $ay}]
        }
        # the box reaches a few units above the letters (line spacing): a wire
        # 0.1 in above a net name, as on a row of IC pins, is not on the text
        lappend out [list [expr {min($x1,$x2)}] [expr {min($y1,$y2) + 3}] [expr {max($x1,$x2)}] [expr {max($y1,$y2)}] alias "N:$name" "net name $name at ([join $loc ,])" $wid]
    }
    foreach s [::orcadai::symbols $page $st] {
        lassign $s kind name id loc hot box
        lassign $box x1 y1 x2 y2
        # 0.7.29: the name box comes from the symbol's own Name display
        # property (location + box, as the parts' texts). GetBoundingBox is the
        # box Capture last drew: after an engine edit it can still be where the
        # symbol was before (an AGND symbol), and a hidden name has no box at all.
        set o ""; catch {set o [::mate::sym_obj $page $st $id]}
        set named 0
        if {$o ne "" && ![catch {set dit [$o NewDisplayPropsIter $st]}]} {
            lassign [::orcadai::pt $o GetLocation $st] sx sy
            set dp [$dit NextProp $st]
            while {$dp != "NULL"} {
                set shown 1; catch {set shown [$dp GetDisplayType $st]}
                if {$shown != 0 && ![catch {::orcadai::dp_box $dp} db]} {
                    lassign $db d1 e1 d2 e2
                    if {$d1 != $d2 || $e1 != $e2} {
                        set x1 [expr {min($x1, $sx + min($d1,$d2))}]; set x2 [expr {max($x2, $sx + max($d1,$d2))}]
                        set y1 [expr {min($y1, $sy + min($e1,$e2))}]; set y2 [expr {max($y2, $sy + max($e1,$e2))}]
                        set named 1
                    }
                }
                set dp [$dit NextProp $st]
            }
            catch {delete_DboDisplayPropsIter $dit}
        }
        if {!$named && $kind ne "global"} {
            # off-pages draw their name with the symbol: keep the drawn box
            set fb ""
            catch {set fb [::orcadai::full_box $o]}
            if {$fb ne ""} {
                lassign $fb fx1 fy1 fx2 fy2
                set x1 [expr {min($x1,$fx1,$fx2)}]; set x2 [expr {max($x2,$fx1,$fx2)}]; set y1 [expr {min($y1,$fy1,$fy2)}]; set y2 [expr {max($y2,$fy1,$fy2)}]
            }
        }
        lappend out [list $x1 $y1 $x2 $y2 $kind "S:$id" "$kind $name at ([join $hot ,])" $hot]
    }
    return $out
}

proc ::mate::text_overlaps {{limit 40}} {
    lassign [::eco::ctx] st page
    set items [::mate::text_items $page $st]
    set bodies {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} { lappend bodies [concat [::orcadai::bbox_of $inst $st] [::orcadai::cstr $inst GetReference]]; set inst [$it NextPartInst $st] }
    catch {delete_DboPagePartInstsIter $it}
    set wires [::mate::page_wires $page $st]
    set tt {}; set tb {}; set tw {}
    set n [llength $items]
    for {set i 0} {$i < $n} {incr i} {
        lassign [lindex $items $i] ax1 ay1 ax2 ay2 ak aown adesc aextra
        set ax1 [expr {$ax1 + 1}]; set ay1 [expr {$ay1 + 1}]; set ax2 [expr {$ax2 - 1}]; set ay2 [expr {$ay2 - 1}]
        if {$ax1 > $ax2 || $ay1 > $ay2} continue
        for {set j [expr {$i + 1}]} {$j < $n} {incr j} {
            lassign [lindex $items $j] bx1 by1 bx2 by2 bk bown bdesc
            if {$bown eq $aown} continue
            if {$ax1 < $bx2 - 1 && $bx1 + 1 < $ax2 && $ay1 < $by2 - 1 && $by1 + 1 < $ay2} { lappend tt "$adesc  <>  $bdesc"; continue }
            # 0.7.29: two texts on one line less than about one letter apart
            # read as one (a reference right next to a net name)
            if {$ay1 < $by2 - 3 && $by1 + 3 < $ay2 && $ax1 < $bx2 + 5 && $bx1 < $ax2 + 5} { lappend tt "$adesc  <>  $bdesc (less than a letter apart)" }
        }
        if {$ak in {part alias}} {
            foreach b $bodies {
                lassign $b bx1 by1 bx2 by2 bref
                if {$ak eq "part" && $bref eq $aown} continue
                if {$ax1 < $bx2 && $bx1 < $ax2 && $ay1 < $by2 && $by1 < $ay2} { lappend tb "$adesc on the body of $bref" }
            }
            foreach w $wires {
                lassign $w wid wx1 wy1 wx2 wy2
                if {$ak eq "alias" && $wid == $aextra} continue
                # a wire through the box (not just along its edge)
                if {$wy1 == $wy2} {
                    if {$wy1 > $ay1 && $wy1 < $ay2 && min($wx1,$wx2) < $ax2 && max($wx1,$wx2) > $ax1} { lappend tw "$adesc crossed by the wire ($wx1,$wy1)-($wx2,$wy2)" }
                } elseif {$wx1 > $ax1 && $wx1 < $ax2 && min($wy1,$wy2) < $ay2 && max($wy1,$wy2) > $ay1} { lappend tw "$adesc crossed by the wire ($wx1,$wy1)-($wx2,$wy2)" }
            }
        }
    }
    # 0.7.30: a wire running through the body of a power / ground / off-page
    # symbol (seen once: a ground symbol pointing down onto its own leg). A leg that
    # only touches the symbol at its connection point is fine.
    set ts {}
    foreach sy [::orcadai::symbols $page $st] {
        lassign $sy skind sname sid sloc shot sbox
        if {[llength $sbox] != 4} continue
        lassign $sbox sx1 sy1 sx2 sy2
        if {$sx1 > $sx2} { lassign [list $sx2 $sx1] sx1 sx2 }
        if {$sy1 > $sy2} { lassign [list $sy2 $sy1] sy1 sy2 }
        foreach w $wires {
            lassign $w wid wx1 wy1 wx2 wy2
            if {$wy1 == $wy2} {
                set hit [expr {$wy1 >= $sy1 && $wy1 <= $sy2 && min($wx1,$wx2) < $sx2 && max($wx1,$wx2) > $sx1}]
            } else {
                set hit [expr {$wx1 >= $sx1 && $wx1 <= $sx2 && min($wy1,$wy2) < $sy2 && max($wy1,$wy2) > $sy1}]
            }
            # a wire along the top or bottom edge of a body 0 high counts only when it enters
            if {$hit} { lappend ts "$skind '$sname' at ([join $shot ,]) crossed by the wire ($wx1,$wy1)-($wx2,$wy2)" }
        }
    }
    set r "page.text_overlaps [::orcadai::cstr $page GetName]: [llength $items] text(s); text on text [llength $tt], text on a part body [llength $tb], wire through a text [llength $tw], wire through a symbol [llength $ts]"
    foreach {lbl l} [list "text on text" $tt "text on a part body" $tb "wire through a text" $tw "wire through a symbol" $ts] {
        if {![llength $l]} continue
        append r "\n$lbl:\n  [join [lrange $l 0 [expr {$limit - 1}]] "\n  "]"
        if {[llength $l] > $limit} { append r "\n  ... [expr {[llength $l] - $limit}] more" }
    }
    return $r
}

# 0.7.28: move part texts (reference, value, shown properties) and net names
# off what they overlap. A part's texts are tried as they are, then stacked to
# the right of the body, to the left, above and below; a net name is moved
# along its own wire. Only texts that read horizontally are moved.
proc ::mate::hit_any {x1 y1 x2 y2 others bodies wires skipref skipwire {ownbody 0}} {
    foreach o $others {
        lassign $o bx1 by1 bx2 by2 bk bown
        if {$bown eq $skipref} continue
        # 0.7.29: keep about a letter between texts side by side
        if {$x1 < $bx2 + 5 && $bx1 - 5 < $x2 && $y1 < $by2 - 1 && $by1 + 1 < $y2} { return 1 }
    }
    foreach b $bodies {
        lassign $b bx1 by1 bx2 by2 bref
        if {$bref eq $skipref && !$ownbody} continue
        if {$x1 < $bx2 && $bx1 < $x2 && $y1 < $by2 && $by1 < $y2} { return 1 }
    }
    foreach w $wires {
        lassign $w wid wx1 wy1 wx2 wy2
        if {$wid == $skipwire} continue
        if {$wy1 == $wy2} {
            if {$wy1 >= $y1 && $wy1 <= $y2 && min($wx1,$wx2) < $x2 && max($wx1,$wx2) > $x1} { return 1 }
        } elseif {$wx1 >= $x1 && $wx1 <= $x2 && min($wy1,$wy2) < $y2 && max($wy1,$wy2) > $y1} { return 1 }
    }
    return 0
}

proc ::mate::fix_texts {{mode report}} {
    if {$mode ni {report apply}} { error "mode is report or apply" }
    lassign [::eco::ctx] st page
    set items [::mate::text_items $page $st]
    set bodies {}
    set insts {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} { lappend bodies [concat [::orcadai::bbox_of $inst $st] [::orcadai::cstr $inst GetReference]]; lappend insts $inst; set inst [$it NextPartInst $st] }
    catch {delete_DboPagePartInstsIter $it}
    set wires [::mate::page_wires $page $st]
    set lines {}
    set moved 0
    # parts whose texts hit something
    foreach inst $insts {
        set ref [::orcadai::cstr $inst GetReference]
        lassign [::orcadai::pt $inst GetLocation $st] lx ly
        lassign [::orcadai::bbox_of $inst $st] bx1 by1 bx2 by2
        set mine {}
        set others {}
        foreach x $items { if {[lindex $x 4] eq "part" && [lindex $x 5] eq $ref} { lappend mine $x } else { lappend others $x } }
        if {![llength $mine]} continue
        set bad 0
        foreach x $mine { lassign $x x1 y1 x2 y2; if {[::mate::hit_any [expr {$x1+1}] [expr {$y1+1}] [expr {$x2-1}] [expr {$y2-1}] $others $bodies $wires $ref -1]} { set bad 1 } }
        if {!$bad} continue
        # the display props, in drawing order
        set dps {}
        set dit [$inst NewDisplayPropsIter $st]
        set dp [$dit NextProp $st]
        while {$dp != "NULL"} {
            set shown 1; catch {set shown [$dp GetDisplayType $st]}
            if {$shown != 0 && [$dp GetRotation $st] == 0 && ![catch {::orcadai::dp_box $dp} b]} {
                lassign $b x1 y1 x2 y2
                if {$x1 != $x2 || $y1 != $y2} { lappend dps [list $dp [expr {min($x1,$x2)}] [expr {min($y1,$y2)}] [expr {abs($x2-$x1)}] [expr {abs($y2-$y1)}] [::orcadai::cstr $dp GetName]] }
            }
            set dp [$dit NextProp $st]
        }
        catch {delete_DboDisplayPropsIter $dit}
        if {![llength $dps]} continue
        set W 0; set H 0
        foreach d $dps { set W [expr {max($W, [lindex $d 3])}]; set H [expr {$H + [lindex $d 4] + 1}] }
        # candidate top-left corners of the stacked column (page coordinates)
        set cy [expr {($by1 + $by2) / 2 - $H / 2}]
        set cands [list \
            [list [expr {$bx2 + 4}] $cy] [list [expr {$bx1 - 4 - $W}] $cy] \
            [list [expr {($bx1 + $bx2) / 2 - $W / 2}] [expr {$by1 - 3 - $H}]] [list [expr {($bx1 + $bx2) / 2 - $W / 2}] [expr {$by2 + 3}]] \
            [list [expr {$bx2 + 14}] $cy] [list [expr {$bx1 - 14 - $W}] $cy] \
            [list [expr {$bx2 + 4}] [expr {$by1 - $H}]] [list [expr {$bx2 + 4}] $by2] ]
        set ok ""
        foreach c $cands {
            lassign $c tx ty
            set y $ty
            set fits 1
            set boxes {}
            foreach d $dps {
                lassign $d dp ox oy w h nm
                set b [list $tx $y [expr {$tx + $w}] [expr {$y + $h}]]
                if {[::mate::hit_any [expr {$tx+1}] [expr {$y+1}] [expr {$tx+$w-1}] [expr {$y+$h-1}] $others $bodies $wires $ref -1 1]} { set fits 0; break }
                lappend boxes [concat $b part $ref]
                set y [expr {$y + $h + 1}]
            }
            if {$fits} { set ok [list $tx $ty $boxes]; break }
        }
        if {$ok eq ""} { lappend lines "  $ref: no free place for its texts found"; continue }
        lassign $ok tx ty boxes
        lappend lines "  $ref: texts moved to ([expr {int($tx)}],[expr {int($ty)}])"
        if {$mode eq "apply"} {
            set y $ty
            foreach d $dps {
                lassign $d dp ox oy w h nm
                lassign [::orcadai::pt $dp GetLocation $st] dlx dly
                # keep the location's offset from the box corner
                set nx [expr {int(round($tx - $lx + ($dlx - $ox)))}]
                set ny [expr {int(round($y - $ly + ($dly - $oy)))}]
                $dp SetLocation [DboTclHelper_sMakeCPoint $nx $ny]
                catch {$dp SetBoundingBoxDirty 1}
                set y [expr {$y + $h + 1}]
            }
            catch {$inst MarkModified}
            incr moved
        }
        # later parts see the new places
        set items [concat $others $boxes]
    }
    # net names: along their own wire
    set amoved 0
    foreach a [::fix::all_aliases $page $st] {
        lassign $a obj name loc id wid
        set me ""
        set others {}
        foreach x $items { if {[lindex $x 5] eq "N:$name" && [lindex $x 7] == $wid} { set me $x } else { lappend others $x } }
        if {$me eq ""} continue
        lassign $me x1 y1 x2 y2
        if {![::mate::hit_any [expr {$x1+1}] [expr {$y1+1}] [expr {$x2-1}] [expr {$y2-1}] $others $bodies $wires "" $wid]} continue
        set w ""
        foreach ww $wires { if {[lindex $ww 0] == $wid} { set w $ww } }
        if {$w eq ""} continue
        lassign $w _ wx1 wy1 wx2 wy2
        if {$wy1 != $wy2} { lappend lines "  net name $name at ([join $loc ,]): on a vertical wire, not moved"; continue }
        lassign $loc ax ay
        set dx1 [expr {$x1 - $ax}]; set dx2 [expr {$x2 - $ax}]
        set best ""; set bd 1e9
        for {set nx [expr {min($wx1,$wx2) + 10}]} {$nx + $dx2 <= max($wx1,$wx2)} {incr nx 10} {
            if {![::mate::hit_any [expr {$nx+$dx1+1}] [expr {$y1+1}] [expr {$nx+$dx2-1}] [expr {$y2-1}] $others $bodies $wires "" $wid]} {
                if {abs($nx - $ax) < $bd} { set bd [expr {abs($nx - $ax)}]; set best $nx }
            }
        }
        if {$best eq ""} { lappend lines "  net name $name at ([join $loc ,]): no free place on its wire ([expr {abs($wx2-$wx1)}] long)"; continue }
        lappend lines "  net name $name: ($ax,$ay) -> ($best,$ay)"
        if {$mode eq "apply"} {
            if {[catch {$obj SetLocation [DboTclHelper_sMakeCPoint $best $ay]; catch {$obj MarkModified}}]} {
                UnSelectAll; SelectObjectById $id; Delete; UnSelectAll
                PlaceNetAlias [::orcadai::uu $page $best] [::orcadai::uu $page $ay] $name
                UnSelectAll
            }
            incr amoved
        }
        set items [concat $others [list [list [expr {$best+$dx1}] $y1 [expr {$best+$dx2}] $y2 alias "N:$name" "net name $name" $wid]]]
    }
    if {$mode eq "apply"} { catch {$page MarkModified}; ::mate::refresh_page $page }
    return "page.fix_texts $mode: [llength $lines] item(s) on something[expr {$mode eq "apply" ? "; part texts moved for $moved part(s), $amoved net name(s) moved" : ""}]\n[join $lines \n]"
}

# 0.7.28: which Tcl / Dbo commands exist (read only; for finding APIs)
proc ::mate::sys_cmds {pattern} {
    set l [lsort [info commands $pattern]]
    return "[llength $l] command(s): [join [lrange $l 0 199] { }]"
}

# 0.7.28: what Capture reports about its windows (read only; for finding a way
# to switch between open designs without the mouse)
proc ::mate::win_probe {} {
    set out {}
    foreach c {GetWindows GetActiveWindow capGetActiveWindow capGetActiveFrameWindow capGetActiveDocumentTitle capGetActiveDocumentPathName GetActiveOpjName capGetActivePMDoc} {
        if {[catch {set r [$c]} e]} { set r "ERR $e" }
        lappend out "$c => [string range $r 0 300]"
    }
    catch {
        foreach w [GetWindows] {
            set t ""
            catch {set t [capGetWindowText $w]}
            lappend out "  window $w text '$t'"
        }
    }
    return [join $out \n]
}

# try to make the window whose title contains TEXT the active one
proc ::mate::win_activate {text} {
    set out {}
    set before ""
    catch {set before [::orcadai::design_path [GetActivePage]]}
    foreach cmd {capFindActivateWindow ChangeActiveWindow CisActivateTab} {
        if {[catch {set r [$cmd $text]} e]} { set r "ERR $e" }
        set now ""
        catch {set now "[::orcadai::design_path [GetActivePage]] / [::orcadai::cstr [GetActivePage] GetName]"}
        lappend out "$cmd => [string range $r 0 200]; active now: $now"
    }
    return "before: $before\n[join $out \n]"
}

# 0.7.28: lines of Capture's own Tcl scripts that use WORD (read only)
proc ::mate::grep_capture {word} {
    set roots {}
    foreach r [list [file join [file dirname [info nameofexecutable]] .. capture tclscripts] {C:/Cadence/SPB_22.1/tools/capture/tclscripts}] { if {[file isdirectory $r]} { lappend roots [file normalize $r] } }
    set out {}
    set n 0
    foreach root [lsort -unique $roots] {
        set todo [list $root]
        while {[llength $todo] && $n < 60} {
            set d [lindex $todo 0]; set todo [lrange $todo 1 end]
            foreach f [glob -nocomplain -directory $d *] {
                if {[file isdirectory $f]} { lappend todo $f; continue }
                if {[file extension $f] ni {.tcl .tm}} continue
                if {[catch {set h [open $f r]; set txt [read $h]; close $h}]} continue
                set ln 0
                foreach l [split $txt \n] {
                    incr ln
                    if {[string first $word $l] >= 0} { lappend out "[file tail $f]:$ln: [string trim [string range $l 0 200]]"; incr n; if {$n >= 60} break }
                }
            }
        }
    }
    return "roots: $roots\n[join $out \n]"
}

# 0.7.28: lines FROM..TO of one of Capture's own Tcl scripts (read only)
proc ::mate::read_capture {name {from 1} {to 80}} {
    set root C:/Cadence/SPB_22.1/tools/capture/tclscripts
    set hit ""
    set todo [list $root]
    while {[llength $todo] && $hit eq ""} {
        set d [lindex $todo 0]; set todo [lrange $todo 1 end]
        foreach f [glob -nocomplain -directory $d *] {
            if {[file isdirectory $f]} { lappend todo $f } elseif {[file tail $f] eq $name} { set hit $f; break }
        }
    }
    if {$hit eq ""} { error "$name not found under $root" }
    set h [open $hit r]; set l [split [read $h] \n]; close $h
    set out {}
    for {set i [expr {$from - 1}]} {$i < min($to, [llength $l])} {incr i} { lappend out "[expr {$i + 1}]: [lindex $l $i]" }
    return "$hit\n[join $out \n]"
}

# ------------------------------------------------------- parts from a design cache
# 0.7.28: parts whose library is missing or whose part number is not in the
# approved cache are placed from a library exported from another design's
# cache (Capture's own export_design_cache, all packages into one library),
# with the properties that design gives each part number. Nothing in that
# design changes, and it need not be the active one.
namespace eval ::mate { variable alt_rows; variable alt_libs }

proc ::mate::alt_file {} { return [file join $::orcadai::srv::dir libs alt_parts.tcl] }

proc ::mate::alt_load {} {
    variable alt_rows
    variable alt_libs
    set alt_rows [dict create]
    set alt_libs {}
    set f [::mate::alt_file]
    if {![file exists $f]} { return 0 }
    set h [open $f r]; fconfigure $h -encoding utf-8; set d [read $h]; close $h
    set alt_rows [lindex $d 0]
    set alt_libs [lindex $d 1]
    return [dict size $alt_rows]
}

proc ::mate::export_cache {dsnpath {libname ""}} {
    set st [DboState]
    set sess $::DboSession_s_pDboSession
    catch {DboSession -this $sess}
    set c [DboTclHelper_sMakeCString $dsnpath]
    set d ""
    if {[catch {set d [$sess GetDesignAndSchematics $c $st]}] || $d eq "" || $d eq "NULL"} { catch {set d [DboSession_GetDesignAndSchematics $sess $c $st]} }
    if {$d eq "" || $d eq "NULL"} { error "cannot read $dsnpath (it must be open in this Capture or readable)" }
    set dir [file join $::orcadai::srv::dir libs]
    file mkdir $dir
    if {$libname eq ""} { set libname "[file rootname [file tail $dsnpath]]_CACHE.OLB" }
    set libpath [file nativename [file join $dir $libname]]
    if {[file exists $libpath]} { error "$libpath exists already; remove it first" }
    set lib [$sess CreateLib [DboTclHelper_sMakeCString $libpath] $st]
    if {[$st Failed] || $lib eq "NULL"} { error "cannot create $libpath" }
    set n 0
    set names {}
    set ci [$d NewCachesIter $st]
    set o [$ci NextCachedObject $st]
    while {$o != "NULL"} {
        if {[$o GetObjectType] == 31} {
            set nm [DboTclHelper_sMakeCString]
            $o GetName $nm
            set pkg [DboLibObjectToDboPackage [DboBaseObjectToDboLibObject $o]]
            if {![catch {$lib CopyPackageAll $pkg $nm $st}]} { incr n; lappend names [DboTclHelper_sGetConstCharPtr $nm] }
        }
        set o [$ci NextCachedObject $st]
    }
    catch {delete_DboLibCachesIter $ci}
    $sess MarkAllLibForSave $lib
    $sess SaveLib $lib
    $sess RemoveLib $lib
    # part number -> symbol and properties, from the parts of that design
    set rows [dict create]
    set skip {^(Reference|Part Reference|Location X-Coordinate|Location Y-Coordinate|Source .*|Implementation.*|Name|Graphic|Primitive|Designator|Color|ID|Power Pins Visible|Value)$}
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            while {$inst != "NULL"} {
                set pn [::orcadai::prop $inst Part_Number]
                if {$pn ne "" && ![dict exists $rows $pn]} {
                    set pl [DboPartInstToDboPlacedInst $inst]
                    set pkg ""
                    catch {set pkg [::orcadai::cstr $pl GetSourcePackageName]}
                    set props {}
                    dict for {k val} [::orcadai::pg_props $inst] { if {![regexp $skip $k] && $val ne ""} { lappend props $k $val } }
                    dict set rows $pn [dict create Part_Number $pn Value [::orcadai::cstr $inst GetPartValue] Schematic_Part $pkg _props $props _lib $libpath]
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
    set h [open [::mate::alt_file] w]; fconfigure $h -encoding utf-8
    puts $h [list $rows [list $libpath]]
    close $h
    ::mate::alt_load
    return "exported $n package(s) of [file tail $dsnpath]'s cache to $libpath; [dict size $rows] part number(s) with symbol and properties in [::mate::alt_file]\nfirst packages: [join [lrange [lsort $names] 0 9] {, }]"
}

# 0.7.28: an off-page connector with its net name on a short wire of its own,
# away from any pin (a list of off-pages for nets drawn with names elsewhere on
# the page). The wire runs right from (X,Y) and is long enough for the name;
# the connector is on its left end (side left) or right end (side right).
proc ::mate::offpage_free {x y name {dir auto} {side left}} {
    lassign [::eco::ctx] st page
    foreach v [list $x $y] { if {![string is integer -strict $v] || $v % 10} { error "X Y are database units on the 0.1 in grid" } }
    set len [expr {int(ceil((7 * [string length $name] + 30) / 10.0)) * 10}]
    set x2 [expr {$x + $len}]
    ::orcadai::page_check $page [expr {$x - 80}] [expr {$y - 15}] [expr {$x2 + 80}] [expr {$y + 15}] "off-page $name"
    set blk [::orcadai::occupied $page $st $x [expr {$y - 12}] $x2 [expr {$y + 2}]]
    if {$blk ne ""} { error "BLOCKED: the wire ($x,$y)-($x2,$y) with its name would touch $blk" }
    set before [::orcadai::all_ids $page $st]
    if {[catch {
        UnSelectAll
        PlaceWire [::orcadai::uu $page $x] [::orcadai::uu $page $y] [::orcadai::uu $page $x2] [::orcadai::uu $page $y]
        UnSelectAll
        set ax [expr {$side eq "left" ? $x + 10 : $x + 10}]
        PlaceNetAlias [::orcadai::uu $page $ax] [::orcadai::uu $page $y] $name
        UnSelectAll
        if {$side eq "left"} {
            set r [::eco::branch_offpage $x $y [expr {$x - 40}] $y $name $dir]
        } else {
            set r [::eco::branch_offpage $x2 $y [expr {$x2 + 40}] $y $name $dir]
        }
    } e]} {
        ::orcadai::rollback $page $st $before
        error "$e (removed again)"
    }
    return "OK off-page '$name' with its name on ($x,$y)-($x2,$y): [lindex [split $r \n] 0]"
}

# 0.7.28: delete the title block whose location is X,Y on the active page
proc ::mate::tb_delete {x y} {
    lassign [::eco::ctx] st page
    set hit ""
    foreach tb [::orcadai::pg_tbs $page $st] { if {[::orcadai::pt $tb GetLocation $st] eq [list $x $y]} { set hit $tb } }
    if {$hit eq ""} { error "no title block at ($x,$y) on this page" }
    set n [llength [::orcadai::pg_tbs $page $st]]
    UnSelectAll; SelectObjectById [$hit GetId $st]; Delete; UnSelectAll
    set m [llength [::orcadai::pg_tbs [GetActivePage] $st]]
    if {$m != $n - 1} { error "VERIFY FAILED: $n title block(s) before, $m after" }
    return "OK title block at ($x,$y) deleted; $m left on the page"
}

# 0.7.28: the BOM of the design being drawn (CSV with ref, value, part_number
# columns): place_db then writes the BOM's Value (the database's may differ)
proc ::mate::bom_load {path} {
    variable bom
    if {![file exists $path]} { error "$path not found" }
    set h [open $path r]; fconfigure $h -encoding utf-8; set lines [split [read $h] \n]; close $h
    set head [split [string trim [lindex $lines 0]] ,]
    set ir [lsearch -nocase $head ref]; set iv [lsearch -nocase $head value]; set ip [lsearch -nocase $head part_number]
    if {$ir < 0 || $iv < 0} { error "the first line must name the columns ref and value (and part_number); got: [lindex $lines 0]" }
    set bom [dict create]
    foreach l [lrange $lines 1 end] {
        set f [split [string trim $l] ,]
        if {[llength $f] <= max($ir,$iv)} continue
        dict set bom [lindex $f $ir] [list [lindex $f $iv] [expr {$ip >= 0 ? [lindex $f $ip] : ""}]]
    }
    return "BOM loaded: [dict size $bom] reference(s) from $path; place_db writes their Value"
}

# 0.7.28: a row of two-pin parts between two rails (decoupling capacitors):
# the parts of REFS (part numbers from the loaded BOM, bom.load) stand upright
# PITCH apart with pin 1 on (X,Y) onwards, pin 1s and pin 2s are joined by
# straight wires from part to part, and RAIL / GND symbols go on the left end.
proc ::mate::cap_row {refs x y rail {gnd GND} {pitch 100} {drop 20}} {
    variable bom
    lassign [::eco::ctx] st page
    if {![info exists bom]} { error "load the BOM first (bom.load)" }
    foreach v [list $x $y $pitch] { if {![string is integer -strict $v] || $v % 10} { error "X Y PITCH are database units on the 0.1 in grid" } }
    set before [::orcadai::all_ids $page $st]
    set out {}
    if {[catch {
        set p1 {}; set p2 {}
        set cx $x
        foreach r $refs {
            if {![dict exists $bom $r]} { error "$r is not in the loaded BOM" }
            set pn [lindex [dict get $bom $r] 1]
            set res [::mate::place_pin $pn 1 $cx $y 0 $r]
            if {![regexp {\{1 \S+ (-?\d+) (-?\d+)\} \{2 \S+ (-?\d+) (-?\d+)\}} $res -> ax ay bx by]} {
                if {![regexp {\{2 \S+ (-?\d+) (-?\d+)\} \{1 \S+ (-?\d+) (-?\d+)\}} $res -> bx by ax ay]} { error "$r: pins not found in '$res'" }
            }
            if {$ax != $bx || $by <= $ay} { error "$r ($pn) does not stand upright with pin 1 on top: $res" }
            lappend p1 [list $ax $ay]; lappend p2 [list $bx $by]
            incr cx $pitch
        }
        # the pin 2 rail runs DROP below the pins (a short stub from each pin),
        # so the texts of the parts (reference, value, rating: about 0.3 in)
        # stay clear of it
        # 0.7.30: parts of different length (resistor 0.4 in, capacitor 0.3 in)
        # in one row: the rail runs DROP below the lowest pin 2 and every pin 2
        # gets a stub down to it
        set low 0
        foreach q $p2 { if {[lindex $q 1] > $low} { set low [lindex $q 1] } }
        set ry [expr {$low + $drop}]
        set p2b {}; set stub2 0
        foreach q $p2 {
            lassign $q bx by
            if {$by < $ry} {
                set stub2 1
                UnSelectAll
                PlaceWire [::orcadai::uu $page $bx] [::orcadai::uu $page $by] [::orcadai::uu $page $bx] [::orcadai::uu $page $ry]
                UnSelectAll
            }
            lappend p2b [list $bx $ry]
        }
        set p2 $p2b
        foreach pl [list $p1 $p2] {
            for {set i 0} {$i < [llength $pl] - 1} {incr i} {
                lassign [lindex $pl $i] ax ay
                lassign [lindex $pl [expr {$i + 1}]] bx by
                if {$ay != $by} { error "pins not in one line: ($ax,$ay) ($bx,$by)" }
                UnSelectAll
                PlaceWire [::orcadai::uu $page $ax] [::orcadai::uu $page $ay] [::orcadai::uu $page $bx] [::orcadai::uu $page $by]
                UnSelectAll
            }
        }
        set first [lindex $refs 0]
        if {[llength $refs] > 1} {
            lappend out [::mate::net_rail $first 1 $rail]
            lappend out [::mate::net_rail $first 2 $gnd]
        } else {
            lappend out [::orcadai::connect_to_net $first 1 $rail power]
            # pin 2 already has its DROP stub: put the symbol on that wire
            if {$stub2} {
                lappend out [::mate::net_rail $first 2 $gnd]
            } else {
                lappend out [::orcadai::connect_to_net $first 2 $gnd ground]
            }
        }
        # every part on the two rails
        foreach r $refs {
            foreach {pin want} [list 1 $rail 2 $gnd] {
                set got [::orcadai::netname [lindex [::orcadai::find_pin $page $r $pin $st] 1] $st]
                if {![string equal -nocase $got $want]} { error "VERIFY FAILED: $r.$pin is on '$got', not '$want'" }
            }
        }
    } e]} {
        set n [::orcadai::rollback $page $st $before]
        error "$e -- removed $n object(s) again"
    }
    return "OK row of [llength $refs] part(s) from ($x,$y), pitch $pitch, between $rail and $gnd\n  [join $out "\n  "]"
}

# 0.7.28: raw text geometry of one part (read only; for calibrating text boxes)
proc ::mate::text_probe {ref} {
    lassign [::eco::ctx] st page
    set inst [::orcadai::find_part $page $ref $st]
    set out "loc [::orcadai::pt $inst GetLocation $st] rot [$inst GetRotation $st] bbox [::orcadai::bbox_of $inst $st] full [::orcadai::full_box $inst]"
    set dit [$inst NewDisplayPropsIter $st]
    set dp [$dit NextProp $st]
    while {$dp != "NULL"} {
        set shown ""; catch {set shown [$dp GetDisplayType $st]}
        set fb ""; catch {set fb [::orcadai::full_box $dp]}
        set ob ""; catch {set ob [::orcadai::bbox_of $dp $st]}
        set fh ""; catch {set f [$dp GetFont $st]; set fh [DboTclHelper_sGetLOGFONTHeight $f]}
        append out "\n  [::orcadai::cstr $dp GetName] shown=$shown loc=[::orcadai::pt $dp GetLocation $st] rot=[$dp GetRotation $st] box=[::orcadai::dp_box $dp] full=$fb offset=$ob fontH=$fh"
        set dp [$dit NextProp $st]
    }
    catch {delete_DboDisplayPropsIter $dit}
    return $out
}

# 0.7.29: clear a page (parts, wires, power/ground symbols, off-pages);
# the title block stays. CONFIRM must be the page name.
proc ::mate::page_clear {confirm} {
    lassign [::eco::ctx] st page
    set here [::orcadai::cstr $page GetName]
    if {$confirm ne $here} { error "give the page name '$here' to confirm" }
    set ids {}
    foreach {newc nextc delc} {
        NewPartInstsIter NextPartInst delete_DboPagePartInstsIter
        NewWiresIter NextWire delete_DboPageWiresIter
        NewGlobalsIter NextGlobal delete_DboPageGlobalsIter
        NewOffPageConnectorsIter NextOffPageConnector delete_DboPageOffPageConnectorsIter
    } {
        if {$newc eq "NewOffPageConnectorsIter"} { set it [$page $newc $st $::IterDefs_ALL] } else { set it [$page $newc $st] }
        set o [$it $nextc $st]
        while {$o != "NULL"} { lappend ids [$o GetId $st]; set o [$it $nextc $st] }
        catch {$delc $it}
    }
    set n 0
    foreach id $ids {
        UnSelectAll
        if {![catch {SelectObjectById $id; Delete}]} { incr n }
    }
    UnSelectAll
    set left 0
    set it [$page NewPartInstsIter $st]
    set o [$it NextPartInst $st]
    while {$o != "NULL"} { incr left; set o [$it NextPartInst $st] }
    catch {delete_DboPagePartInstsIter $it}
    set it [$page NewWiresIter $st]
    set o [$it NextWire $st]
    while {$o != "NULL"} { incr left; set o [$it NextWire $st] }
    catch {delete_DboPageWiresIter $it}
    ::mate::refresh_page $page
    return "page.clear $here: [llength $ids] object(s), $n deleted, $left part(s)/wire(s) left; title block kept"
}

# 0.7.29: straight wires point to point. SPEC: polylines separated by ';',
# each 'x y x y ...' (database units). Each segment goes through wire.draw
# (refused off the page or along a wire); stops at the first refusal.
proc ::mate::wire_path {spec {join ""}} {
    lassign [::eco::ctx] st page
    set before [::orcadai::all_ids $page $st]
    if {[catch {::mate::wire_path_draw $spec $join} r]} {
        ::orcadai::rollback $page $st $before
        error "$r -- nothing kept"
    }
    # 0.7.29: every pin whose end lies on a drawn segment must now be joined:
    # a wire end must be at the pin (Capture merges two straight wires that meet
    # on a pin it does not see, and a wire through a pin's end never joins it)
    set segs {}
    foreach pl [split $spec ";"] {
        set pts [regexp -all -inline {\-?\d+} $pl]
        for {set i 0} {$i + 3 < [llength $pts]} {incr i 2} { lappend segs [lrange $pts $i [expr {$i+3}]] }
    }
    set bad {}
    foreach p [::orcadai::all_pins $page $st] {
        lassign $p id net hx hy
        set hit 0
        foreach sg $segs { lassign $sg x1 y1 x2 y2; if {[::orcadai::on_seg $hx $hy $x1 $y1 $x2 $y2]} { set hit 1; break } }
        if {!$hit} continue
        if {![llength [::eco::wires_at $page $st $hx $hy]]} { lappend bad "[regsub {@[-0-9,]+} $id {}] at ($hx,$hy)" }
    }
    if {[llength $bad]} {
        ::orcadai::rollback $page $st $before
        error "NOT JOINED: the wires pass the pin(s) [join $bad {, }] without a wire end there (Capture merged the wires, or a segment runs through a pin); nothing kept. Draw the wire in pieces that end on each pin; if that fails too, place the part again"
    }
    return $r
}

proc ::mate::wire_path_draw {spec {join ""}} {
    set out {}; set n 0
    foreach pl [split $spec ";"] {
        set pts [regexp -all -inline {\-?\d+} $pl]
        if {[llength $pts] < 4 || [llength $pts] % 2} { error "polyline '$pl' needs x y pairs, at least two points" }
        for {set i 0} {$i + 3 < [llength $pts]} {incr i 2} {
            lassign [lrange $pts $i [expr {$i+3}]] x1 y1 x2 y2
            if {$x1 != $x2 && $y1 != $y2} { error "segment ($x1,$y1)-($x2,$y2) is not straight; drawn so far: $n" }
            if {[catch {::fix::wire_draw $x1 $y1 $x2 $y2 $join} r]} { error "segment ($x1,$y1)-($x2,$y2): $r; drawn so far: $n" }
            incr n
        }
    }
    return "wire.path: $n segment(s) drawn"
}

# 0.7.29: delete every wire on the page (net names on them go too); parts,
# symbols and off-pages stay. CONFIRM must be the page name.
proc ::mate::wires_clear {confirm} {
    lassign [::eco::ctx] st page
    set here [::orcadai::cstr $page GetName]
    if {$confirm ne $here} { error "give the page name '$here' to confirm" }
    set ids {}
    set it [$page NewWiresIter $st]
    set o [$it NextWire $st]
    while {$o != "NULL"} { lappend ids [$o GetId $st]; set o [$it NextWire $st] }
    catch {delete_DboPageWiresIter $it}
    foreach id $ids { UnSelectAll; catch {SelectObjectById $id; Delete} }
    UnSelectAll
    ::mate::refresh_page $page
    return "page.clear_wires $here: [llength $ids] wire(s) deleted"
}

# 0.7.29: raw geometry of the power / ground / off-page symbols near X,Y (read only)
proc ::mate::sym_probe {x y {r 60}} {
    lassign [::eco::ctx] st page
    set out {}
    foreach s [::orcadai::symbols $page $st] {
        lassign $s kind name id loc hot box
        lassign $hot hx hy
        if {abs($hx - $x) > $r || abs($hy - $y) > $r} continue
        set o [::mate::sym_obj $page $st $id]
        set fb ""; catch {set fb [::orcadai::full_box $o]}
        set rot ""; catch {set rot [$o GetRotation $st]}
        append out "$kind $name id=$id loc=$loc hot=$hot rot=$rot box=$box full=$fb"
        if {![catch {set dit [$o NewDisplayPropsIter $st]}]} {
            set dp [$dit NextProp $st]
            while {$dp != "NULL"} {
                set shown ""; catch {set shown [$dp GetDisplayType $st]}
                append out "\n   dp [::orcadai::cstr $dp GetName] shown=$shown loc=[::orcadai::pt $dp GetLocation $st] rot=[$dp GetRotation $st] box=[::orcadai::dp_box $dp]"
                set dp [$dit NextProp $st]
            }
            catch {delete_DboDisplayPropsIter $dit}
        }
        append out "\n"
    }
    return $out
}

# 0.7.29: shown properties with no value are drawn by Capture as '<Name>'
# (e.g. '<Characteristic>' under an IC). Hide them. MODE report|apply,
# WHAT page (default) or 'REF REF ...'.
proc ::mate::hide_empty {{mode report} {what page}} {
    if {$mode ni {report apply}} { error "mode is report or apply" }
    lassign [::eco::ctx] st page
    set only {}
    if {$what ne "page"} { set only $what }
    set out {}; set n 0; set bad 0
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} {
        set ref [::orcadai::cstr $inst GetReference]
        if {![llength $only] || $ref in $only} {
            if {![catch {set dit [$inst NewDisplayPropsIter $st]}]} {
                set dp [$dit NextProp $st]
                while {$dp != "NULL"} {
                    set shown 1; catch {set shown [$dp GetDisplayType $st]}
                    set nm [::orcadai::cstr $dp GetName]
                    if {$shown != 0 && $nm ni {"Part Reference" Value}} {
                        set v [::orcadai::prop $inst $nm]
                        if {[string trim $v] eq ""} {
                            if {$mode eq "apply"} {
                                set ok 0; set errs {}
                                foreach form {{$dp SetDisplayType 0 $st} {$dp SetDisplayType $st 0} {DboDisplayProp_sSetDisplayType $dp 0 $st} {$dp SetDisplayType 0}} {
                                    if {[catch [subst -nocommands $form] e]} { lappend errs $e; continue }
                                    set now 1; catch {set now [$dp GetDisplayType $st]}
                                    lappend errs "ran, now $now"
                                    if {$now == 0} { set ok 1; break }
                                }
                                if {$ok} { incr n; lappend out "  $ref $nm hidden" } else { incr bad; lappend out "  $ref $nm: could not hide ([join $errs { | }])" }
                            } else {
                                incr n; lappend out "  $ref $nm (empty, shown)"
                            }
                        }
                    }
                    set dp [$dit NextProp $st]
                }
                catch {delete_DboDisplayPropsIter $dit}
            }
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {$mode eq "apply" && $n} { catch {$page MarkModified}; ::mate::refresh_page $page }
    return "page.hide_empty $mode: $n empty shown propert(y/ies)[expr {$bad ? ", $bad not hidden" : ""}]\n[join $out \n]"
}

# 0.7.29: put the shown texts of a part (reference, value, ...) as a block
# whose top-left corner is X,Y (absolute, database units), one line every
# 10 units, in their present order. For spots fix_texts does not try.
proc ::mate::texts_at {ref x y} {
    lassign [::eco::ctx] st page
    foreach v [list $x $y] { if {![string is integer -strict $v]} { error "X and Y are integers (database units)" } }
    set inst [::orcadai::find_part $page $ref $st]
    lassign [::orcadai::pt $inst GetLocation $st] lx ly
    set dps {}
    set dit [$inst NewDisplayPropsIter $st]
    set dp [$dit NextProp $st]
    while {$dp != "NULL"} {
        set shown 1; catch {set shown [$dp GetDisplayType $st]}
        if {$shown != 0} {
            lassign [::orcadai::pt $dp GetLocation $st] dx dy
            lappend dps [list $dp $dy]
        }
        set dp [$dit NextProp $st]
    }
    catch {delete_DboDisplayPropsIter $dit}
    if {![llength $dps]} { error "$ref shows no texts" }
    set i 0
    foreach d [lsort -integer -index 1 $dps] {
        set dp [lindex $d 0]
        $dp SetLocation [DboTclHelper_sMakeCPoint [expr {$x - $lx}] [expr {$y - $ly + 10 * $i}]]
        incr i
    }
    catch {$page MarkModified}
    ::mate::refresh_page $page
    return "OK $i text(s) of $ref now from ($x,$y)"
}

# 0.7.29: power / ground / off-page symbols stacked on one point with the
# same name: keep one, delete the others (they change no connection).
proc ::mate::dedupe_symbols {{mode report}} {
    if {$mode ni {report apply}} { error "mode is report or apply" }
    lassign [::eco::ctx] st page
    set seen {}; set dup {}
    foreach s [::orcadai::symbols $page $st] {
        lassign $s kind name id loc hot box
        set k "$kind|[string toupper $name]|[join $hot ,]"
        if {[dict exists $seen $k]} { lappend dup [list $id "$kind $name at ([join $hot ,])"] } else { dict set seen $k $id }
    }
    set out {}
    foreach d $dup {
        lassign $d id desc
        if {$mode eq "apply"} { UnSelectAll; if {[catch {SelectObjectById $id; Delete} e]} { lappend out "  $desc: $e" } else { lappend out "  $desc: extra copy deleted" }
        } else { lappend out "  $desc: extra copy" }
    }
    UnSelectAll
    if {$mode eq "apply" && [llength $dup]} { catch {$page MarkModified}; ::mate::refresh_page $page }
    return "page.dedupe_symbols $mode: [llength $dup] extra symbol(s)\n[join $out \n]"
}

# 0.7.29: rename one page (name only; numbers, title blocks, parts untouched)
proc ::mate::page_rename {old new} {
    if {![regexp {^[A-Za-z0-9_+.()-]{1,31}$} $new]} { error "new name: letters, digits and _ + . ( ) - only, at most 31 characters" }
    lassign [::orcadai::pg_scan] design path schs pages
    ::orcadai::pg_guard $path
    set hit ""
    foreach p $pages {
        if {[dict get $p name] eq $new} { error "a page called '$new' exists already" }
        if {[dict get $p name] eq $old} { set hit $p }
    }
    if {$hit eq ""} { error "no page called '$old'" }
    ::orcadai::pg_rename [dict get $hit sch] [dict get $hit pg] $new
    catch {[dict get $hit pg] MarkModified}
    return "OK page '$old' is now '$new' (nothing else changed; not saved)"
}

# 0.7.29: copy the drawing of another page of this design onto the active page
# under new references: every part of SRC (placed with the part number the
# loaded BOM gives its new reference, same place, rotation and mirror, texts
# where they were), every wire, power / ground symbol, net name and off-page
# connector, moved by DX,DY. REFMAP 'OLD=NEW OLD=NEW ...' (OLD=NEW:PARTNUMBER
# where the BOM has no part number); NETMAP 'OLD=NEW ...' renames power
# symbols, net names and off-pages ('-' = none). Afterwards the nets of the
# new parts must match those of SRC pin for pin (names through NETMAP), or
# everything drawn is removed again.
proc ::mate::page_clone {src refmap {netmap -} {dx 0} {dy 0}} {
    return [::mate::clone_core $src "" $refmap $netmap $dx $dy]
}

# 0.7.31: copy only what lies inside REGION 'X1,Y1,X2,Y2' of SRC, which may be
# the active page itself (two equal phases on one page): parts whose body and
# pins lie inside, wires with both ends inside, power / ground symbols,
# off-pages and net names whose point lies inside. Nets the region shares with
# the rest of the page by name (no NETMAP entry) join the existing nets of that
# name: they are listed. Refused, and everything removed again, when nets that
# were apart before are joined afterwards (a name left out of NETMAP).
proc ::mate::page_clone_region {src region refmap {netmap -} {dx 0} {dy 0}} {
    if {![regexp {^(-?\d+),(-?\d+),(-?\d+),(-?\d+)$} $region -> a b c d]} { error "REGION is X1,Y1,X2,Y2 in database units" }
    return [::mate::clone_core $src [list [expr {min($a,$c)}] [expr {min($b,$d)}] [expr {max($a,$c)}] [expr {max($b,$d)}]] $refmap $netmap $dx $dy]
}

proc ::mate::clone_in {reg x y} {
    if {$reg eq ""} { return 1 }
    lassign $reg a b c d
    return [expr {$x >= $a && $x <= $c && $y >= $b && $y <= $d}]
}

proc ::mate::clone_core {src reg refmap netmap dx dy} {
    lassign [::eco::ctx] st page
    foreach v [list $dx $dy] { if {![string is integer -strict $v] || $v % 10} { error "DX and DY are multiples of 10 (database units)" } }
    lassign [::orcadai::pg_scan] design path schs pages
    set sp ""
    foreach p $pages { if {[dict get $p name] eq $src} { set sp [dict get $p pg] } }
    if {$sp eq ""} { error "no page '$src' in this design" }
    set same [expr {[::orcadai::cstr $sp GetName] eq [::orcadai::cstr $page GetName]}]
    if {$same && $reg eq ""} { error "the source is the active page: give a region (page.clone_region)" }
    if {$same && $dx == 0 && $dy == 0} { error "on the same page DX,DY cannot both be 0" }
    # maps
    set rm {}; set pnm {}
    foreach e $refmap {
        if {![regexp {^([^=]+)=([^:=]+)(?::(.+))?$} $e -> o n pn]} { error "refmap entry '$e' is not OLD=NEW or OLD=NEW:PARTNUMBER" }
        dict set rm $o $n
        if {$pn ne ""} { dict set pnm $n $pn }
    }
    set nm {}
    if {$netmap ne "-"} {
        foreach e $netmap {
            if {![regexp {^([^=]+)=(.+)$} $e -> o n]} { error "netmap entry '$e' is not OLD=NEW" }
            dict set nm [string toupper $o] $n
        }
    }
    proc ::mate::clone_name {nm n} { if {[dict exists $nm [string toupper $n]]} { return [dict get $nm [string toupper $n]] }; return $n }
    set g [$page GetPhysicalGranularity]
    # ---- read the source page
    set sparts {}
    set it [$sp NewPartInstsIter $st]
    set i [$it NextPartInst $st]
    while {$i != "NULL"} {
        set r [::orcadai::cstr $i GetReference]
        if {$reg ne ""} {
            set inside 1
            lassign [::orcadai::bbox_of $i $st] b1 b2 b3 b4
            if {![::mate::clone_in $reg $b1 $b2] || ![::mate::clone_in $reg $b3 $b4]} { set inside 0 }
            foreach q [::mate::inst_pins $i $st] { if {![::mate::clone_in $reg [lindex $q 2] [lindex $q 3]]} { set inside 0 } }
            if {!$inside} {
                if {[dict exists $rm $r]} { catch {delete_DboPagePartInstsIter $it}; error "$r is in the refmap but not wholly inside the region" }
                set i [$it NextPartInst $st]; continue
            }
        }
        if {![dict exists $rm $r]} { catch {delete_DboPagePartInstsIter $it}; error "the refmap has no new reference for $r of $src" }
        set nr [dict get $rm $r]
        if {[dict exists $pnm $nr]} { set pn [dict get $pnm $nr] } elseif {[info exists ::mate::bom] && [dict exists $::mate::bom $nr]} {
            set pn [lindex [dict get $::mate::bom $nr] 1]
        } else { catch {delete_DboPagePartInstsIter $it}; error "no part number for $nr: load the BOM (bom.load) or write $r=$nr:PARTNUMBER" }
        set mir 0; catch {set mir [$i GetMirror $st]}
        set pins {}
        foreach q [::mate::inst_pins $i $st] { lappend pins [lindex $q 0] [list [lindex $q 2] [lindex $q 3]] }
        set texts {}
        catch {
            set dit [$i NewDisplayPropsIter $st]
            set dp [$dit NextProp $st]
            while {$dp != "NULL"} {
                lappend texts [list [::orcadai::cstr $dp GetName] [::orcadai::pt $dp GetLocation $st] [$dp GetDisplayType $st]]
                set dp [$dit NextProp $st]
            }
            catch {delete_DboDisplayPropsIter $dit}
        }
        lappend sparts [dict create ref $r new $nr pn $pn loc [::orcadai::pt $i GetLocation $st] rot [$i GetRotation $st] mir $mir pins $pins texts $texts]
        set i [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    set swires {}
    set it [$sp NewWiresIter $st]
    set w [$it NextWire $st]
    set cut 0
    while {$w != "NULL"} {
        set ww [concat [::orcadai::pt $w GetStartPoint $st] [::orcadai::pt $w GetEndPoint $st]]
        lassign $ww x1 y1 x2 y2
        set in1 [::mate::clone_in $reg $x1 $y1]; set in2 [::mate::clone_in $reg $x2 $y2]
        if {$in1 && $in2} { lappend swires $ww } elseif {$in1 || $in2} { incr cut }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    set ssyms {}
    set carried {}; set local {}
    foreach s_ [::orcadai::symbols $sp $st] {
        lassign [lindex $s_ 4] hx_ hy_
        if {[::mate::clone_in $reg $hx_ $hy_]} { lappend ssyms $s_; if {[lindex $s_ 0] eq "global"} { lappend carried [string toupper [lindex $s_ 1]] } }
    }
    set saliases {}
    foreach a [::fix::all_aliases $sp $st] {
        lassign [lindex $a 2] ax_ ay_
        if {[::mate::clone_in $reg $ax_ $ay_]} { lappend saliases [list [lindex $a 1] [lindex $a 2]]; lappend carried [string toupper [lindex $a 1]]; lappend local [string toupper [lindex $a 1]] }
    }
    set soff {}
    foreach o [::fix::offpages $sp $st] {
        lassign [lindex $o 3] ox_ oy_
        if {[::mate::clone_in $reg $ox_ $oy_]} { lappend soff $o; lappend carried [string toupper [lindex $o 1]]; lappend local [string toupper [lindex $o 1]] }
    }
    # source connectivity: pin -> net
    set snet {}
    set inreg {}
    foreach sp_ $sparts { dict set inreg [dict get $sp_ ref] 1 }
    foreach p [::orcadai::all_pins $sp $st] {
        lassign $p id net
        regexp {^(.*)@[-0-9,]+\.(.*)$} $id -> r pn
        if {![dict exists $inreg $r]} continue
        dict set snet "[dict get $rm $r].$pn" $net
    }
    # nets of the target page before: two of them must not be joined afterwards
    set pre {}
    foreach p [::orcadai::all_pins $page $st] { lassign $p id net; if {$net ni {"" "-"}} { dict set pre $id $net } }
    # ---- draw
    set before [::orcadai::all_ids $page $st]
    set log {}
    if {[catch {
        foreach sp_ $sparts {
            dict with sp_ {}
            lassign $loc lx ly
            set want {}
            foreach {pn_ xy} $pins { lappend want $pn_ [list [expr {[lindex $xy 0] + $dx}] [expr {[lindex $xy 1] + $dy}]] }
            set ok 0; set tried {}
            foreach m [list [expr {$mir ? "h" : 0}] [expr {$mir ? "v" : "h"}] [expr {$mir ? 0 : "v"}] hv] {
                set b2 [::orcadai::all_ids $page $st]
                ::eco::place_db $pn [expr {($lx + $dx) / double($g)}] [expr {($ly + $dy) / double($g)}] $rot - $new $m
                set inst [::orcadai::find_part $page $new $st]
                set got {}
                foreach q [::mate::inst_pins $inst $st] { lappend got [lindex $q 0] [list [lindex $q 2] [lindex $q 3]] }
                set same 1
                foreach {k v} $want { if {![dict exists $got $k] || [dict get $got $k] ne $v} { set same 0; break } }
                if {$same} { set ok 1; break }
                lappend tried $m
                ::orcadai::rollback $page $st $b2
            }
            if {!$ok} { error "$new ($pn) does not land on the pins of $ref in any rotation / mirror (tried [join $tried ,]); its symbol differs" }
            # texts where they were
            set dit [$inst NewDisplayPropsIter $st]
            set dp [$dit NextProp $st]
            while {$dp != "NULL"} {
                set n [::orcadai::cstr $dp GetName]
                foreach t $texts {
                    lassign $t tn tl tt
                    if {$tn ne $n} continue
                    catch {$dp SetLocation [DboTclHelper_sMakeCPoint {*}$tl]}
                    catch {if {[$dp GetDisplayType $st] != $tt} { $dp SetDisplayType $tt $st }}
                }
                set dp [$dit NextProp $st]
            }
            catch {delete_DboDisplayPropsIter $dit}
        }
        lappend log "[llength $sparts] part(s)"
        set n 0
        foreach w $swires {
            lassign $w x1 y1 x2 y2
            ::fix::wire_draw [expr {$x1 + $dx}] [expr {$y1 + $dy}] [expr {$x2 + $dx}] [expr {$y2 + $dy}] join
            incr n
        }
        lappend log "$n wire(s)"
        set n 0
        foreach s $ssyms {
            lassign $s kind name id loc hot bb
            if {$kind ne "global"} continue
            lassign $hot hx hy
            set nn [::mate::clone_name $nm $name]
            if {[::fix::points $hot $bb] eq "down"} {
                ::fix::gnd [expr {$hx + $dx}] [expr {$hy + $dy}] $nn join
            } else {
                ::fix::power [expr {$hx + $dx}] [expr {$hy + $dy}] $nn "" join
            }
            incr n
        }
        lappend log "$n power / ground symbol(s)"
        # off-page connectors: the same symbol and turn as on the source page
        foreach o $soff {
            lassign $o oid oname osym ohot
            set orot 0
            catch {set orot [[::mate::sym_obj $sp $st $oid] GetRotation $st]}
            ::eco::place_sym $page $st offpage $::eco::capsym $osym [::mate::clone_name $nm $oname] [expr {[lindex $ohot 0] + $dx}] [expr {[lindex $ohot 1] + $dy}] $orot
        }
        lappend log "[llength $soff] off-page(s)"
        # 0.7.32: a renamed net name can be longer than the old one and no
        # longer fit where the old one was: it is left out and listed (the
        # connection itself is by wire); write it with eco.label afterwards
        set unwritten {}
        set nw 0
        foreach a $saliases {
            lassign $a name loc
            lassign $loc ax ay
            set nn [::mate::clone_name $nm $name]
            if {[catch {::fix::alias [expr {$ax + $dx}] [expr {$ay + $dy}] $nn} ae]} {
                if {[string match "*no room*" $ae] && ![string equal -nocase $nn $name]} { lappend unwritten [list $nn [expr {$ax + $dx}] [expr {$ay + $dy}]]; continue }
                error $ae
            }
            incr nw
        }
        lappend log "$nw net name(s)"
    } e]} {
        ::orcadai::rollback $page $st $before
        error "NOT CLONED: $e -- everything drawn was removed again"
    }
    # ---- verify: same partition of pins into nets, names through NETMAP
    set dnet {}
    foreach p [::orcadai::all_pins $page $st] {
        lassign $p id net
        regexp {^(.*)@[-0-9,]+\.(.*)$} $id -> r pn
        if {[dict exists $snet "$r.$pn"]} { dict set dnet "$r.$pn" $net }
    }
    set sg {}; set dg {}
    dict for {k v} $snet { dict lappend sg $v $k }
    dict for {k v} $dnet { dict lappend dg $v $k }
    set bad {}
    dict for {sn pinsS} $sg {
        set pinsS [lsort $pinsS]
        set k [lindex $pinsS 0]
        if {![dict exists $dnet $k]} { lappend bad "$k missing"; continue }
        set dn [dict get $dnet $k]
        set pinsD [lsort [dict get $dg $dn]]
        if {$pinsS ne $pinsD} { lappend bad "net '$sn' -> '$dn': pins differ"; continue }
        set skipn 0
        foreach u $unwritten { if {[string equal -nocase [lindex $u 0] [::mate::clone_name $nm $sn]]} { set skipn 1 } }
        if {!$skipn && ![::orcadai::is_auto_net $sn] && ($reg eq "" || [string toupper $sn] in $carried) && ![string equal -nocase [::mate::clone_name $nm $sn] $dn]} { lappend bad "net '$sn' came out as '$dn'" }
        if {$sn in {"" "-"} && $dn ni {"" "-"}} { lappend bad "$k unconnected on $src but on '$dn'" }
    }
    # nets that were apart before must still be apart
    set post {}
    foreach p [::orcadai::all_pins $page $st] { lassign $p id net; dict set post $id $net }
    set seen {}
    dict for {id net} $pre {
        if {![dict exists $post $id]} continue
        set an [dict get $post $id]
        if {[dict exists $seen $an] && [dict get $seen $an] ne $net} { lappend bad "nets '[dict get $seen $an]' and '$net' of the page were joined (as '$an')" } else { dict set seen $an $net }
    }
    # a net name of the region that is neither renamed nor declared shared
    # (NAME=NAME in NETMAP) must not reach pins that were there before
    if {$reg ne ""} {
        foreach n [lsort -unique $local] {
            if {[dict exists $nm $n]} continue
            foreach p [::orcadai::all_pins $page $st] {
                lassign $p id net
                if {[string equal -nocase $net $n] && ![dict exists $dnet [regsub {@[-0-9,]+\.} $id .]]} {
                    lappend bad "the name '$n' is not in NETMAP and joins the new pins to existing pins of '$n': write $n=<new name>, or $n=$n if the net is shared"
                    break
                }
            }
        }
    }
    if {[llength $bad]} {
        ::orcadai::rollback $page $st $before
        error "NOT CLONED, nets differ from $src: [join [lrange $bad 0 9] {; }][expr {[llength $bad] > 10 ? " ..." : ""}] -- everything drawn was removed again"
    }
    catch {$page MarkModified}
    ::mate::refresh_page $page
    set r "OK cloned [expr {$reg eq "" ? $src : "region [join $reg ,] of $src"}] onto [::orcadai::cstr $page GetName] (moved $dx,$dy): [join $log {, }]; nets match the source pin for pin ([dict size $sg] net(s))"
    if {$reg ne ""} { append r "\nwires crossing the region edge, not copied: $cut" }
    if {[llength $unwritten]} {
        set ul {}
        foreach u $unwritten { lappend ul "[lindex $u 0] (was at [lindex $u 1],[lindex $u 2])" }
        append r "\nNOT WRITTEN, no room for the longer name (write them with eco.label): [join $ul {; }]"
    }
    set shared {}
    dict for {k v} $nm { if {[string equal -nocase $k $v]} { lappend shared $v } }
    if {[llength $shared]} { append r "\nshared on purpose (NAME=NAME), the new pins joined the existing nets: [join [lsort -unique $shared] {, }]" }
    return $r
}

proc ::orcadai::srv::t_open_design {path {pg ""} {force 0}} {
    return [::orcadai::open_design $path $pg [string is true -strict $force]]
}
proc ::orcadai::srv::t_reload {} { return [::mate::reload] }

namespace eval ::orcadai::run {
    variable cmds
    dict set cmds eco.branch_offpage {::eco::branch_offpage 5 7 edit}
    dict set cmds eco.offpage        {::eco::offpage        3 6 edit}
    dict set cmds lib.pins           {::mate::lib_pins      1 2 edit}
    dict set cmds eco.place_pin      {::mate::place_pin     4 8 edit}
    dict set cmds eco.move_part      {::mate::move_part     3 3 edit}
    dict set cmds page.rail_legs     {::mate::rail_legs     0 1 edit}
    dict set cmds page.titleblock    {::mate::tb_info       0 0 read}
    dict set cmds page.titleblock_copy {::mate::tb_copy     0 0 read}
    dict set cmds page.titleblock_set  {::mate::tb_set      0 3 edit}
    dict set cmds page.titleblock_text {::mate::tb_text     2 3 edit}
    dict set cmds lib.check_list     {::mate::lib_check_list 1 1 read}
    dict set cmds parts.copy         {::mate::parts_copy    2 2 design}
    dict set cmds parts.paste        {::mate::parts_paste   1 1 edit}
    dict set cmds eco.net_rail       {::mate::net_rail      3 3 edit}
    dict set cmds part.swap_refs     {::mate::swap_refs     2 2 edit}
    dict set cmds page.text_overlaps {::mate::text_overlaps 0 1 read}
    dict set cmds page.fix_texts     {::mate::fix_texts     0 1 edit}
    dict set cmds sys.cmds           {::mate::sys_cmds      1 1 design}
    dict set cmds sys.win_probe      {::mate::win_probe     0 0 design}
    dict set cmds sys.win_activate   {::mate::win_activate  1 1 design}
    dict set cmds sys.grep_capture   {::mate::grep_capture  1 1 design}
    dict set cmds sys.read_capture   {::mate::read_capture  1 3 design}
    dict set cmds lib.export_cache   {::mate::export_cache  1 2 design}
    dict set cmds eco.offpage_free   {::mate::offpage_free  3 5 edit}
    dict set cmds page.titleblock_delete {::mate::tb_delete 2 2 edit}
    dict set cmds bom.load           {::mate::bom_load      1 1 design}
    dict set cmds eco.cap_row        {::mate::cap_row       4 7 edit}
    dict set cmds sys.text_probe     {::mate::text_probe    1 1 read}
    dict set cmds page.clear         {::mate::page_clear    1 1 edit}
    dict set cmds sys.sym_probe      {::mate::sym_probe     2 3 read}
    dict set cmds page.hide_empty    {::mate::hide_empty    0 2 edit}
    dict set cmds part.texts_at      {::mate::texts_at      3 3 edit}
    dict set cmds page.rename        {::mate::page_rename   2 2 design}
    dict set cmds page.clone         {::mate::page_clone    2 5 edit}
    dict set cmds page.clone_region  {::mate::page_clone_region 3 6 edit}
    dict set cmds sys.expect_design  {::orcadai::expect_design 0 1 design}
    dict set cmds page.dedupe_symbols {::mate::dedupe_symbols 0 1 edit}
    dict set cmds wire.path          {::mate::wire_path     1 2 edit}
    dict set cmds page.clear_wires   {::mate::wires_clear   1 1 edit}
}

catch {::mate::alt_load}
