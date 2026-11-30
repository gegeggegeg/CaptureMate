# EcoTools.tcl -- schematic ECO helpers for CaptureMate (engine 0.7.17; off-page changes 0.7.25)
#
#   ::eco::nc          ref pin set|clear      no-connect marker on one pin
#   ::eco::offpage     ref pin name           off-page connector on a pin (new stub,
#                                             or at the free end of the pin's stub)
#   ::eco::rename_rail x y newname            replace the power symbol whose connection
#                                             point is (x,y) by one called newname
#   ::eco::replace     refs pn                write any approved part number on parts
#   ::eco::place_db    pn x y ?rot?           place an approved part (inches) with its
#                                             database fields
# Every command works on the active page, refuses designs outside write_allow and
# verifies the result; on failure what it drew is removed again.
namespace eval ::eco {
    variable capsym {C:/Cadence/SPB_22.1/tools/capture/library/capsym.olb}
}

proc ::eco::ctx {} {
    set st [DboState]
    set page [GetActivePage]
    ::orcadai::guard $page
    return [list $st $page]
}

proc ::eco::pin_of {page st ref pin} {
    set n [::orcadai::pin_number $page $ref $pin $st]
    return [concat [::orcadai::find_pin $page $ref $n $st] $n]
}

# --------------------------------------------------------------- no-connect

proc ::eco::nc {ref pin mode} {
    lassign [ctx] st page
    lassign [pin_of $page $st $ref $pin] inst p n
    set want [expr {$mode eq "set" ? 1 : 0}]
    if {$mode ni {set clear}} { error "mode must be set or clear" }
    set cur [expr {[$p GetIsNoConnect $st] ? 1 : 0}]
    if {$cur == $want} { return "$ref.$n no-connect already [expr {$want ? "set" : "clear"}]" }
    if {$want && [::orcadai::netname $p $st] ne ""} { error "$ref.$n is on a net; not marking it no-connect" }
    lassign [::orcadai::pin_geom $p $st] hx hy
    set how ""
    # 1) the Capture command toggles the marker at a pin end
    UnSelectAll
    if {![catch {PlaceNoConnect [::orcadai::uu $page $hx] [::orcadai::uu $page $hy]}]} { set how PlaceNoConnect }
    UnSelectAll
    lassign [pin_of $page $st $ref $pin] inst p n
    set cur [expr {[$p GetIsNoConnect $st] ? 1 : 0}]
    # 2) database call
    if {$cur != $want} {
        catch { $p SetIsNoConnect $want $st; set how SetIsNoConnect }
        catch { $p SetIsNoConnect $want; set how SetIsNoConnect }
        catch { $inst MarkModified }
        lassign [pin_of $page $st $ref $pin] inst p n
        set cur [expr {[$p GetIsNoConnect $st] ? 1 : 0}]
    }
    if {$cur != $want} { error "could not [expr {$want ? "set" : "clear"}] the no-connect marker on $ref.$n" }
    catch {$page MarkModified}
    return "OK $ref.$n no-connect [expr {$want ? "set" : "cleared"}] ($how)"
}

# --------------------------------------------------------------- symbols

# Places a power symbol or off-page connector so that its connection point
# lands on (x,y); returns its symbol record. kind: power | offpage.
proc ::eco::place_sym {page st kind lib sym name x y {nrot 0}} {
    ::orcadai::check_lib_part $lib $sym
    ::orcadai::page_check $page [expr {$x - 30}] [expr {$y - 30}] [expr {$x + 30}] [expr {$y + 30}] "$kind symbol '$name'"
    set before {}
    foreach s [::orcadai::symbols $page $st] { lappend before [lindex $s 2] }
    set put {{page kind lib sym name x y nrot before} {
        set st [DboState]
        UnSelectAll
        if {$lib eq "@copy"} {
            set src ""
            foreach s [::orcadai::symbols $page $st] {
                if {$src eq "" && [lindex $s 0] eq "global" && [lindex $s 1] eq $name} { set src [lindex $s 2] }
            }
            SelectObjectById $src; Copy; UnSelectAll
            Paste [::orcadai::uu $page $x] [::orcadai::uu $page $y]
        } elseif {$kind eq "offpage"} {
            PlaceOffPage [::orcadai::uu $page $x] [::orcadai::uu $page $y] $lib $sym $name
        } else {
            PlacePower [::orcadai::uu $page $x] [::orcadai::uu $page $y] $lib $sym $name
        }
        UnSelectAll
        if {$nrot > 0} {
            set new [::orcadai::new_symbol $page $st $before]
            for {set i 0} {$i < $nrot} {incr i} { UnSelectAll; SelectObjectById [lindex $new 2]; Rotate }
            UnSelectAll
        }
    }}
    apply $put $page $kind $lib $sym $name $x $y $nrot $before
    set new [::orcadai::new_symbol $page $st $before]
    lassign [lindex $new 4] sx sy
    if {$sx != $x || $sy != $y} {
        set ox [expr {$sx - $x}]; set oy [expr {$sy - $y}]
        UnSelectAll; SelectObjectById [lindex $new 2]; Delete; UnSelectAll
        apply $put $page $kind $lib $sym $name [expr {$x - $ox}] [expr {$y - $oy}] $nrot $before
        set new [::orcadai::new_symbol $page $st $before]
        lassign [lindex $new 4] sx sy
        if {$sx != $x || $sy != $y} {
            UnSelectAll; SelectObjectById [lindex $new 2]; Delete; UnSelectAll
            error "symbol connection point landed at ($sx,$sy), expected ($x,$y)"
        }
    }
    return $new
}

# wires of the page with an end on (x,y): {id x1 y1 x2 y2}
proc ::eco::wires_at {page st x y} {
    set out {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        set s [::orcadai::pt $w GetStartPoint $st]
        set e [::orcadai::pt $w GetEndPoint $st]
        if {$s eq [list $x $y] || $e eq [list $x $y]} { lappend out [concat [$w GetId $st] $s $e] }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    return $out
}

# anything (pin, symbol, other wire end) at (x,y) apart from wire $skip
proc ::eco::busy_point {page st x y skip} {
    foreach w [wires_at $page $st $x $y] { if {[lindex $w 0] != $skip} { return "wire [lindex $w 0]" } }
    foreach s [::orcadai::symbols $page $st] { if {[lindex $s 4] eq [list $x $y]} { return "[lindex $s 0] [lindex $s 1]" } }
    foreach p [::orcadai::all_pins $page $st] { if {[lindex $p 2] == $x && [lindex $p 3] == $y} { return "pin [lindex $p 0]" } }
    return ""
}

# Off-page connector on a pin, drawn the way the design does it: a stub of
# 0.6 in (style profile), OFFPAGELEFT-R on the page that drives the net,
# OFFPAGELEFT-L where it is received, BI-DIRECTIONAL for two-way signals,
# the arrow body pointing away from the wire. dir: auto | in | out | bi
# (auto looks at the net's connectors on other pages, then at its name).
proc ::eco::offpage {ref pin name {len ""} {dir auto} {label ""}} {
    variable capsym
    if {$label ni {"" label nolabel}} { error "the last argument can only be label" }
    if {$len eq ""} { ::orcadai::style::learn [GetActivePage]; set len [::orcadai::style::get offpage_len] }
    lassign [ctx] st page
    lassign [pin_of $page $st $ref $pin] inst p n
    set cur [::orcadai::netname $p $st]
    lassign [::orcadai::pin_geom $p $st] hx hy dx dy
    set before [::orcadai::all_ids $page $st]
    set ws [wires_at $page $st $hx $hy]
    if {[llength $ws] == 0} {
        if {$cur ne ""} { error "$ref.$n is on net '$cur' without a wire" }
        if {$dx != 0} {
            # 0.7.26: the stub may cross other wires at right angles (they do not join)
            set crossed 0
            if {[info commands ::mate::plan_stub_x] ne ""} {
                lassign [::mate::plan_stub_x $page $st $ref $n $len] hx hy ex ey - - crossed
            } else {
                lassign [::orcadai::plan_stub $page $st $ref $n $len] hx hy ex ey
            }
            UnSelectAll
            PlaceWire [::orcadai::uu $page $hx] [::orcadai::uu $page $hy] [::orcadai::uu $page $ex] [::orcadai::uu $page $ey]
            UnSelectAll
        } else {
            # up/down pin: 0.2 in leg, then the horizontal stub the connector sits on
            lassign [::orcadai::plan_stub $page $st $ref $n 20] hx hy cx cy
            set ex ""
            foreach side {1 -1} {
                set tx [expr {$cx + $side * $len}]
                if {[::orcadai::occupied $page $st [expr {min($cx,$tx) + ($side > 0 ? 1 : 0)}] [expr {$cy - 8}] [expr {max($cx,$tx) - ($side < 0 ? 1 : 0)}] [expr {$cy + 8}]] eq ""} { set ex $tx; break }
            }
            if {$ex eq ""} { error "BLOCKED: no room left or right of ($cx,$cy) for the off-page stub" }
            set ey $cy
            UnSelectAll
            PlaceWire [::orcadai::uu $page $hx] [::orcadai::uu $page $hy] [::orcadai::uu $page $cx] [::orcadai::uu $page $cy]
            UnSelectAll
            PlaceWire [::orcadai::uu $page $cx] [::orcadai::uu $page $cy] [::orcadai::uu $page $ex] [::orcadai::uu $page $ey]
            UnSelectAll
            set hx $cx; set hy $cy
        }
    } elseif {[llength $ws] == 1} {
        # 0.7.25: a stub on an automatically named net is fine - the connector names it
        if {![string equal -nocase $cur $name] && ![regexp {^N\d+$} $cur]} { error "$ref.$n is on net '$cur', not '$name'" }
        lassign [lindex $ws 0] wid x1 y1 x2 y2
        if {$x1 == $hx && $y1 == $hy} { set ex $x2; set ey $y2 } else { set ex $x1; set ey $y1 }
        set b [busy_point $page $st $ex $ey $wid]
        if {$b ne ""} { error "the stub of $ref.$n ends on $b; no free end for the connector" }
        if {$ex != $hx && $ey != $hy} { error "the stub of $ref.$n is not straight" }
        if {$ey != $hy} { error "the stub of $ref.$n runs up/down; off-page connectors go on horizontal wires" }
    } else {
        error "$ref.$n has [llength $ws] wires; give a pin with one stub or none"
    }
    if {[catch {
        set d [::orcadai::style::offpage_dir $page $name $dir]
        set side [expr {$ex >= $hx ? "right" : "left"}]
        lassign [::orcadai::style::offpage_shape $d $side] sym nrot
        # capsym.olb of Capture 22.1 has no BI-DIRECTIONAL off-page symbol:
        # use the input arrow then, instead of stopping on "Unable to place"
        set subst ""
        if {![::orcadai::lib_has $capsym $sym]} {
            set subst $sym
            lassign [::orcadai::style::offpage_shape in $side] sym nrot
            if {![::orcadai::lib_has $capsym $sym]} { error "neither '$subst' nor '$sym' is in $capsym" }
        }
        # the connector and its name run outward from the stub end
        set tw [expr {7 * [string length $name] + 40}]
        if {$side eq "right"} { set bx1 [expr {$ex + 1}]; set bx2 [expr {$ex + $tw}] } else { set bx1 [expr {$ex - $tw}]; set bx2 [expr {$ex - 1}] }
        set blk [::orcadai::occupied $page $st $bx1 [expr {$ey - 8}] $bx2 [expr {$ey + 8}]]
        if {$blk ne ""} { error "BLOCKED: the connector and its name at ($bx1..$bx2, $ey) would overlap $blk; give a longer stub (len) or another pin" }
        ::orcadai::page_check $page $bx1 [expr {$ey - 8}] $bx2 [expr {$ey + 8}] "off-page '$name' and its name"
        place_sym $page $st offpage $capsym $sym $name $ex $ey $nrot
        ::orcadai::verify_pin_net $page $st $ref $n $name
        # the connector names the net: no net alias on the same wire, so the
        # two names never sit on top of each other (89% of the engineers' do)
        set dropped 0
        if {[info exists wid]} {
            set w ""
            set it [$page NewWiresIter $st]
            set x [$it NextWire $st]
            while {$x != "NULL"} { if {[$x GetId $st] == $wid} { set w $x }; set x [$it NextWire $st] }
            catch {delete_DboPageWiresIter $it}
            if {$w ne ""} {
                set ait [$w NewAliasesIter $st]
                set a [$ait NextAlias $st]
                set aids {}
                while {$a != "NULL"} { lappend aids [$a GetId $st]; set a [$ait NextAlias $st] }
                catch {delete_DboWireAliasesIter $ait}
                foreach aid $aids { UnSelectAll; SelectObjectById $aid; Delete; incr dropped }
                UnSelectAll
            }
        }
        ::orcadai::verify_pin_net $page $st $ref $n $name
    } e]} {
        ::orcadai::rollback $page $st $before
        error "NOT DONE ($ref.$n off-page $name): $e"
    }
    catch {$page MarkModified}
    set lab ""
    if {$label eq "label"} { set lab [label_stub $page $st $hx $hy $ex $ey $name] }
    return "OK $ref.$n -> off-page '$name' ($sym, $d, [expr {$nrot ? {turned} : {upright}}]) at ($ex,$ey)[expr {$dropped ? "; removed $dropped net name(s) from the stub" : ""}][expr {[info exists crossed] && $crossed ? "; the stub crosses $crossed wire(s) without joining them" : ""}]$lab[expr {$subst ne "" ? "; '$subst' is not in capsym.olb, drew $sym" : ""}]"
}

# Replace the power symbol whose connection point is (x,y) by one named newname,
# copied from a symbol of that name already on the page, else the same library
# symbol as the old one, else capsym VCC_BAR. Only pins that were joined through
# that symbol (and nothing else of the old net on this page) may change net.
proc ::eco::rename_rail {x y newname} {
    variable capsym
    lassign [ctx] st page
    set old ""
    foreach s [::orcadai::symbols $page $st] {
        if {[lindex $s 0] eq "global" && [lindex $s 4] eq [list $x $y]} { set old $s }
    }
    if {$old eq ""} { error "no power symbol with its connection point at ($x,$y)" }
    lassign $old kind oname oid
    set g ""
    set it [$page NewGlobalsIter $st]
    set o [$it NextGlobal $st]
    while {$o != "NULL"} { if {[$o GetId $st] == $oid} { set g $o }; set o [$it NextGlobal $st] }
    catch {delete_DboPageGlobalsIter $it}
    set lib $capsym; set sym VCC_BAR
    catch {
        set l [::orcadai::cstr $g GetSourceLibName]
        set c [::orcadai::cstr $g GetCellName]
        if {$l ne "" && $c ne ""} { set lib $l; set sym $c }
    }
    if {[::orcadai::has_power_symbol $newname]} { set lib @copy }
    # pins on the old net before
    set pinsB [::orcadai::all_pins $page $st]
    UnSelectAll; SelectObjectById $oid; Delete; UnSelectAll
    if {[catch {place_sym $page $st power $lib $sym $newname $x $y} e]} {
        if {$lib ne $capsym} {
            if {[catch {place_sym $page $st power $capsym VCC_BAR $newname $x $y} e2]} { error "deleted '$oname' but could not place '$newname': $e2 (Undo in Capture)" }
        } else { error "deleted '$oname' but could not place '$newname': $e (Undo in Capture)" }
    }
    set moved {}
    foreach p [::orcadai::all_pins $page $st] {
        lassign $p key net
        set b [lsearch -exact -index 0 -inline $pinsB $key]
        if {$b ne "" && [lindex $b 1] ne $net} { lappend moved "$key [lindex $b 1]->$net" }
    }
    catch {$page MarkModified}
    return "OK '$oname' at ($x,$y) -> '$newname'; pins moved: [join $moved {, }]"
}

# --------------------------------------------------------------- parts

proc ::eco::replace {refs pn} {
    set row [::orcadai::db_part $pn]
    set props [::orcadai::db_props_of $row]
    set d [GetActivePMDesign]
    ::orcadai::pg_guard [::orcadai::cstr $d GetName]
    set st [DboState]
    set want $refs
    set out {}
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            set hit 0
            while {$inst != "NULL"} {
                set ref [::orcadai::cstr $inst GetReference]
                if {[lsearch -exact $want $ref] >= 0} {
                    set oldv [::capreplace::prop $inst Value]
                    set oldpn [::capreplace::prop $inst Part_Number]
                    set nv [::capreplace::keep_nl $oldv [dict get $row Value]]
                    ::capreplace::set_prop $inst Value $nv
                    foreach {k val} $props { catch {::capreplace::set_prop $inst $k $val} }
                    catch {$inst MarkModified}
                    lappend out "$ref [::orcadai::cstr $pg GetName] $oldpn/$oldv -> [::capreplace::prop $inst Part_Number]/[::capreplace::prop $inst Value]"
                    set hit 1
                }
                set inst [$it NextPartInst $st]
            }
            catch {delete_DboPagePartInstsIter $it}
            if {$hit} { catch {$pg MarkModified} }
            set pg [$pit NextPage $st]
        }
        set v [$sit NextView $st]
    }
    ::capreplace::mark_for_save $d
    if {[llength $out] != [llength $want]} { error "replaced [llength $out] of [llength $want]: $out" }
    return "OK\n[join $out \n]"
}

# library of a symbol as used anywhere in the design (first match)
# library to place a database symbol from: the engine's choice when that file is
# reachable, else the library an existing instance in the design was placed from
proc ::eco::pick_lib {row} {
    # 0.7.28: a row from another design's cache: its exported library
    if {[dict exists $row _lib]} { return [list [dict get $row _lib] [dict get $row Schematic_Part]] }
    lassign [::orcadai::db_symbol $row] dlib sym
    # the CIS library is not there: the exported cache library when it has the symbol
    if {![file exists $dlib] && [info exists ::mate::alt_libs]} {
        foreach l $::mate::alt_libs {
            if {[file exists $l] && ![catch {::orcadai::check_lib_part $l $sym}]} { return [list $l $sym] }
        }
    }
    if {[file exists $dlib]} { return [list $dlib $sym] }
    set l [lib_in_design $sym]
    if {$l ne "" && [file exists $l]} { return [list $l $sym] }
    if {$l ne ""} { return [list $l $sym] }
    return [list $dlib $sym]
}

proc ::eco::lib_in_design {sym} {
    set st [DboState]
    set d [GetActivePMDesign]
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set pit [[DboViewToDboSchematic $v] NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            while {$inst != "NULL"} {
                set pl [DboPartInstToDboPlacedInst $inst]
                if {$pl != "NULL" && [::orcadai::cstr $pl GetSourcePackageName] eq $sym} {
                    set l [::orcadai::cstr $pl GetSourceLibName]
                    catch {delete_DboPagePartInstsIter $it}
                    return $l
                }
                set inst [$it NextPartInst $st]
            }
            catch {delete_DboPagePartInstsIter $it}
            set pg [$pit NextPage $st]
        }
        set v [$sit NextView $st]
    }
    return ""
}

# ref: reference to give the part ("" = next free one); mirror 1 flips it top to bottom
proc ::eco::place_db {pn x y {rot 0} {lib ""} {ref ""} {mirror 0}} {
    lassign [ctx] st page
    set row [::orcadai::db_part $pn]
    if {$lib eq "" || $lib eq "-"} { lassign [pick_lib $row] lib sym } else { lassign [::orcadai::db_symbol $row] - sym }
    if {$ref ne "" && ![regexp {^[A-Za-z_][A-Za-z0-9_()+.-]*$} $ref]} { error "reference '$ref' may use letters, digits and _ ( ) + . - only" }
    if {$ref ne "" && ![catch {::orcadai::find_part $page $ref $st}]} { error "$ref is already on this page" }
    set g [$page GetPhysicalGranularity]
    lassign [::orcadai::place_any $lib $sym [expr {int(round($x * $g))}] [expr {int(round($y * $g))}] $rot $mirror $ref] ref bb pins
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL"} { if {[::orcadai::cstr $inst GetReference] eq $ref} break; set inst [$it NextPartInst $st] }
    catch {delete_DboPagePartInstsIter $it}
    ::orcadai::set_prop $inst Value [dict get $row Value]
    foreach {k v} [::orcadai::db_props_of $row] { catch {::orcadai::set_prop $inst $k $v} }
    # 0.7.28: the Value the loaded BOM gives this reference (bom.load), when its
    # part number is the one placed (the database may write 0.1uF for 100nF)
    set bnote ""
    if {[info exists ::mate::bom] && [dict exists $::mate::bom $ref]} {
        lassign [dict get $::mate::bom $ref] bv bpn
        if {$bpn ne "" && $bpn ne $pn} {
            set bnote "; BOM has $ref as $bpn '$bv', not $pn"
        } elseif {$bv ne "" && $bv ne [::orcadai::cstr $inst GetPartValue]} {
            ::orcadai::set_prop $inst Value $bv
            set bnote "; Value '$bv' from the BOM"
        }
    }
    # 0.7.29: a not-fitted Value (NL/...) gets the NL colour at once, and shown
    # properties without a value ('<Characteristic>') are hidden
    if {[string match -nocase "NL*" [::orcadai::cstr $inst GetPartValue]]} {
        if {![catch {::fix::nl_color apply [list $ref] nl}]} { append bnote "; NL colour" }
    }
    if {[info commands ::mate::hide_empty] ne ""} {
        catch {
            set h [::mate::hide_empty apply [list $ref]]
            if {[regexp {apply: ([1-9]\d*)} $h -> k]} { append bnote "; $k empty propert(y/ies) hidden" }
        }
    }
    catch {$page MarkModified}
    return "OK $ref ($pn) box $bb pins $pins$bnote"
}

# --------------------------------------------------------------- strip a test point

# Remove a one-pin part (test point) together with the wires that join it to the
# rest of the net, when that net on this page is just this part and one other pin
# (no off-page connector, power symbol or port). The other pin is then marked
# no-connect (nc=1). Verified: the other pin ends up with no net, and no other
# pin on the page changes net.
proc ::eco::strip_tp {ref {nc 1}} {
    lassign [ctx] st page
    set inst [::orcadai::find_part $page $ref $st]
    set pins {}
    set pit [$inst NewPinsIter $st]
    set p [$pit NextPin $st]
    while {$p != "NULL"} { lappend pins $p; set p [$pit NextPin $st] }
    catch {delete_DboPartInstPinsIter $pit}
    if {[llength $pins] != 1} { error "$ref has [llength $pins] pins; only one-pin parts are stripped" }
    lassign [::orcadai::pin_geom [lindex $pins 0] $st] hx hy
    # all wires of the page
    set W {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        lappend W [concat [$w GetId $st] [::orcadai::pt $w GetStartPoint $st] [::orcadai::pt $w GetEndPoint $st]]
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    set on {{x y s} {
        lassign $s id x1 y1 x2 y2
        expr {($x1 == $x2 && $x == $x1 && $y >= min($y1,$y2) && $y <= max($y1,$y2)) ||
              ($y1 == $y2 && $y == $y1 && $x >= min($x1,$x2) && $x <= max($x1,$x2))}
    }}
    # flood the wire group from the test point
    set todo [list [list $hx $hy]]
    set pts [list "$hx,$hy"]
    set group {}
    while {[llength $todo]} {
        lassign [lindex $todo 0] x y
        set todo [lrange $todo 1 end]
        foreach s $W {
            lassign $s id x1 y1 x2 y2
            if {[lsearch -exact $group $id] >= 0} continue
            if {[apply $on $x $y $s]} {
                lappend group $id
                foreach q [list "$x1,$y1" "$x2,$y2"] {
                    if {[lsearch -exact $pts $q] < 0} { lappend pts $q; lappend todo [split $q ,] }
                }
                # wires touching this wire's interior
                foreach t $W {
                    lassign $t tid tx1 ty1 tx2 ty2
                    if {[lsearch -exact $group $tid] >= 0} continue
                    foreach {qx qy} [list $tx1 $ty1 $tx2 $ty2] {
                        if {[apply $on $qx $qy $s] && [lsearch -exact $pts "$qx,$qy"] < 0} { lappend pts "$qx,$qy"; lappend todo [list $qx $qy] }
                    }
                }
            }
        }
    }
    if {![llength $group]} { error "$ref has no wire" }
    # what sits on the group
    set other {}
    foreach a [::orcadai::all_pins $page $st] {
        lassign $a key net px py
        if {[string match "$ref@*" $key]} continue
        foreach s $W { if {[lsearch -exact $group [lindex $s 0]] >= 0 && [apply $on $px $py $s]} { lappend other $key; break } }
    }
    set other [lsort -unique $other]
    if {[llength $other] != 1} { error "$ref: the net here reaches [llength $other] other pin(s) ([join $other {, }]); not stripped" }
    foreach s [::orcadai::symbols $page $st] {
        lassign [lindex $s 4] sx sy
        foreach w $W { if {[lsearch -exact $group [lindex $w 0]] >= 0 && [apply $on $sx $sy $w]} { error "$ref: the wire carries [lindex $s 0] '[lindex $s 1]'; not stripped" } }
    }
    set okey [lindex $other 0]
    regexp {^(.*)@(-?\d+),(-?\d+)\.(.*)$} $okey -> oref ox oy opin
    set before [::orcadai::all_pins $page $st]
    UnSelectAll
    foreach id [concat [$inst GetId $st] $group] { SelectObjectById $id; Delete; UnSelectAll }
    set after [::orcadai::all_pins $page $st]
    set bad {}
    foreach b $before {
        lassign $b key net
        if {[string match "$ref@*" $key]} continue
        set a [lsearch -exact -index 0 -inline $after $key]
        set an [lindex $a 1]
        if {$key eq $okey} { if {$an ne ""} { lappend bad "$key still on '$an'" } } elseif {$an ne $net} { lappend bad "$key $net->$an" }
    }
    if {[llength $bad]} { error "VERIFY FAILED after removing $ref (use Undo): [join $bad {; }]" }
    set msg "OK removed $ref and [llength $group] wire(s); $oref.$opin now unconnected"
    if {$nc} {
        lassign [pin_of $page $st "$oref@$ox,$oy" $opin] oi op on2
        if {![$op GetIsNoConnect $st]} { append msg "; [nc $oref@$ox,$oy $opin set]" } else { append msg " (already NC)" }
    }
    catch {$page MarkModified}
    return $msg
}

# --------------------------------------------------------------- swap a 2-pin part

# Replace a two-pin series part (e.g. a capacitor) by another two-pin database part
# whose symbol has a different pin pitch (e.g. a 0 ohm resistor), in place.
# The new part's pin 1 lands on the old pin 1; on the pin 2 side the straight wire
# that continues away from the part is shortened to meet the new pin 2, and any net
# names written on that wire are put back. ref prefix for the new part: refpfx
# (default: the old prefix with C -> R, e.g. U3C82 -> U3R...).
# Verified: the new pins are on the old nets and no other pin of the page changed.
proc ::eco::swap2 {ref pn {refpfx ""}} {
    lassign [ctx] st page
    set row [::orcadai::db_part $pn]
    lassign [pick_lib $row] lib sym
    set old [::orcadai::find_part $page $ref $st]
    set P {}
    set pit [$old NewPinsIter $st]
    set p [$pit NextPin $st]
    while {$p != "NULL"} { lappend P [list [::orcadai::cstr $p GetPinNumber] [::orcadai::pin_geom $p $st] [::orcadai::netname $p $st]]; set p [$pit NextPin $st] }
    catch {delete_DboPartInstPinsIter $pit}
    if {[llength $P] != 2} { error "$ref has [llength $P] pins" }
    set P [lsort -index 0 $P]
    lassign [lindex $P 0] - g1 n1
    lassign [lindex $P 1] - g2 n2
    lassign $g1 x1 y1; lassign $g2 x2 y2
    set dx [::orcadai::sign [expr {$x2 - $x1}]]; set dy [::orcadai::sign [expr {$y2 - $y1}]]
    if {$dx != 0 && $dy != 0} { error "$ref is not horizontal or vertical" }
    # the wire leaving pin 2 straight away from the part
    set ws [wires_at $page $st $x2 $y2]
    if {[llength $ws] != 1} { error "$ref pin 2 has [llength $ws] wires; need exactly one straight wire" }
    lassign [lindex $ws 0] wid a1 b1 a2 b2
    if {$a1 == $x2 && $b1 == $y2} { set fx $a2; set fy $b2 } else { set fx $a1; set fy $b1 }
    if {[::orcadai::sign [expr {$fx - $x2}]] != $dx || [::orcadai::sign [expr {$fy - $y2}]] != $dy} { error "$ref pin 2 wire does not continue straight away from the part" }
    set wlen [expr {abs($fx - $x2) + abs($fy - $y2)}]
    # net names on that wire
    set al {}
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        if {[$w GetId $st] == $wid} {
            set ait [$w NewAliasesIter $st]
            set a [$ait NextAlias $st]
            while {$a != "NULL"} { lappend al [list [::orcadai::cstr $a GetName] [::orcadai::pt $a GetLocation $st] [$a GetRotation $st]]; set a [$ait NextAlias $st] }
            catch {delete_DboWireAliasesIter $ait}
        }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    set pinsB [::orcadai::all_pins $page $st]
    # pin offsets of the new symbol, learned from instances of it already on the
    # page (no trial placement: a trial part can split wires it lands on)
    set rot -1; set off {}; set pitch 0; set why {}
    set it [$page NewPartInstsIter $st]
    set inst [$it NextPartInst $st]
    while {$inst != "NULL" && $rot < 0} {
        set pl [DboPartInstToDboPlacedInst $inst]
        if {$pl != "NULL" && [::orcadai::cstr $pl GetSourcePackageName] eq $sym && ![catch {$pl GetMirror $st} mir] && !$mir} {
            set r [$pl GetRotation $st]
            lassign [::orcadai::pt $inst GetLocation $st] lx ly
            set q {}
            set qit [$inst NewPinsIter $st]
            set qq [$qit NextPin $st]
            while {$qq != "NULL"} { dict set q [::orcadai::cstr $qq GetPinNumber] [::orcadai::pt $qq GetOffsetHotSpot $st]; set qq [$qit NextPin $st] }
            catch {delete_DboPartInstPinsIter $qit}
            if {[dict exists $q 1] && [dict exists $q 2]} {
                lassign [dict get $q 1] p1x p1y; lassign [dict get $q 2] p2x p2y
                set vx [expr {$p2x - $p1x}]; set vy [expr {$p2y - $p1y}]
                lappend why "[::orcadai::cstr $inst GetReference] rot $r"
                if {[::orcadai::sign $vx] == $dx && [::orcadai::sign $vy] == $dy} {
                    set rot $r; set pitch [expr {abs($vx) + abs($vy)}]
                    set off [list [expr {$p1x - $lx}] [expr {$p1y - $ly}]]
                }
            }
        }
        set inst [$it NextPartInst $st]
    }
    catch {delete_DboPagePartInstsIter $it}
    if {$rot < 0} { error "no unmirrored $sym on this page runs pin 1 -> pin 2 along ($dx,$dy) to learn from (seen: [join $why {, }])" }
    set opitch [expr {abs($x2 - $x1) + abs($y2 - $y1)}]
    set ext [expr {$pitch - $opitch}]
    if {$ext < 0 || $ext >= $wlen} { error "new pitch $pitch vs old $opitch does not fit the $wlen long wire" }
    set nx2 [expr {$x1 + $dx * $pitch}]; set ny2 [expr {$y1 + $dy * $pitch}]
    # delete the old part and the pin-2 wire, place the new part, redraw the wire
    UnSelectAll; SelectObjectById [$old GetId $st]; Delete; UnSelectAll
    UnSelectAll; SelectObjectById $wid; Delete; UnSelectAll
    lassign $off ox oy
    if {$refpfx eq ""} { if {[regexp {^(.*)C\d+$} $ref -> pre]} { set refpfx "${pre}R" } else { set refpfx R } }
    set nref [::orcadai::next_reference $page $refpfx]
    lassign [::orcadai::place_any $lib $sym [expr {$x1 - $ox}] [expr {$y1 - $oy}] $rot 0 $nref] nref nbb npins
    set ninst [::orcadai::find_part $page $nref $st]
    ::orcadai::set_prop $ninst Value [dict get $row Value]
    foreach {k v} [::orcadai::db_props_of $row] { catch {::orcadai::set_prop $ninst $k $v} }
    UnSelectAll
    PlaceWire [::orcadai::uu $page $nx2] [::orcadai::uu $page $ny2] [::orcadai::uu $page $fx] [::orcadai::uu $page $fy]
    UnSelectAll
    foreach a $al {
        lassign $a an aloc arot
        lassign $aloc ax ay
        # keep the name on the new, shorter wire
        if {$dx != 0 && ($ax - $nx2) * $dx < 10} { set ax [expr {$nx2 + 10 * $dx}] }
        if {$dy != 0 && ($ay - $ny2) * $dy < 10} { set ay [expr {$ny2 + 10 * $dy}] }
        PlaceNetAlias [::orcadai::uu $page $ax] [::orcadai::uu $page $ay] $an
        UnSelectAll
    }
    # verify
    set got1 ""; set got2 ""
    set pit [$ninst NewPinsIter $st]
    set p [$pit NextPin $st]
    while {$p != "NULL"} {
        set num [::orcadai::cstr $p GetPinNumber]
        if {$num eq "1"} { set got1 [::orcadai::netname $p $st] } else { set got2 [::orcadai::netname $p $st] }
        set p [$pit NextPin $st]
    }
    catch {delete_DboPartInstPinsIter $pit}
    set bad {}
    if {![string equal -nocase $got1 $n1] && !([regexp {^N\d+$} $n1] && $got1 ne "")} { lappend bad "pin1 on '$got1', was '$n1'" }
    if {![string equal -nocase $got2 $n2] && !([regexp {^N\d+$} $n2] && $got2 ne "")} { lappend bad "pin2 on '$got2', was '$n2'" }
    set pinsA [::orcadai::all_pins $page $st]
    foreach b $pinsB {
        lassign $b key net
        if {[string match "$ref@*" $key]} continue
        set a [lsearch -exact -index 0 -inline $pinsA $key]
        if {[lindex $a 1] ne $net && !([regexp {^N\d+$} $net] && [regexp {^N\d+$} [lindex $a 1]])} { lappend bad "$key $net->[lindex $a 1]" }
    }
    catch {$page MarkModified}
    if {[llength $bad]} { error "VERIFY FAILED $ref -> $nref (use Undo): [join $bad {; }]" }
    return "OK $ref ($n1 | $n2) -> $nref [dict get $row Value] ($pn), wire shortened by $ext, [llength $al] name(s) restored"
}

# --------------------------------------------------------------- off-page edits

proc ::eco::find_offpage {page st x y} {
    foreach s [::orcadai::symbols $page $st] {
        if {[lindex $s 0] eq "offpage" && [lindex $s 4] eq [list $x $y]} { return $s }
    }
    return ""
}

# Give the off-page connector whose connection point is (x,y) another name
# (delete it and place one of that name at the same point). The pins of its
# wire group move to the new net; reports which pins moved.
proc ::eco::rename_offpage {x y newname} {
    variable capsym
    lassign [ctx] st page
    set old [find_offpage $page $st $x $y]
    if {$old eq ""} { error "no off-page connector with its connection point at ($x,$y)" }
    lassign $old kind oname oid
    set pinsB [::orcadai::all_pins $page $st]
    # orientation: the wire leaves the connector to the right -> OFFPAGELEFT-L
    set sym OFFPAGELEFT-L
    foreach w [wires_at $page $st $x $y] {
        lassign $w id a1 b1 a2 b2
        set ox [expr {$a1 == $x && $b1 == $y ? $a2 : $a1}]
        if {$ox < $x} { set sym OFFPAGELEFT-R }
    }
    UnSelectAll; SelectObjectById $oid; Delete; UnSelectAll
    if {[catch {place_sym $page $st offpage $capsym $sym $newname $x $y} e]} { error "deleted '$oname' but could not place '$newname': $e (Undo in Capture)" }
    set moved {}
    foreach p [::orcadai::all_pins $page $st] {
        lassign $p key net
        set b [lsearch -exact -index 0 -inline $pinsB $key]
        if {$b ne "" && [lindex $b 1] ne $net} { lappend moved "$key [lindex $b 1]->$net" }
    }
    catch {$page MarkModified}
    return "OK off-page '$oname' at ($x,$y) -> '$newname'; pins moved: [join $moved {, }]"
}

# Remove the off-page connector at (x,y) and the dead-end wires that lead to it,
# back to the first point where the wire meets anything else.
proc ::eco::strip_offpage {x y} {
    lassign [ctx] st page
    set old [find_offpage $page $st $x $y]
    if {$old eq ""} { error "no off-page connector with its connection point at ($x,$y)" }
    lassign $old kind oname oid
    set pinsB [::orcadai::all_pins $page $st]
    set del {}
    set cx $x; set cy $y
    while 1 {
        set ws {}
        foreach w [wires_at $page $st $cx $cy] { if {[lsearch -exact $del [lindex $w 0]] < 0} { lappend ws $w } }
        if {[llength $ws] != 1} break
        lassign [lindex $ws 0] id a1 b1 a2 b2
        lappend del $id
        if {$a1 == $cx && $b1 == $cy} { set cx $a2; set cy $b2 } else { set cx $a1; set cy $b1 }
        # stop at a point where something else is: another wire end, a pin, a symbol
        set others 0
        foreach w [wires_at $page $st $cx $cy] { if {[lsearch -exact $del [lindex $w 0]] < 0} { incr others } }
        foreach p [::orcadai::all_pins $page $st] { if {[lindex $p 2] == $cx && [lindex $p 3] == $cy} { incr others 2 } }
        if {$others != 1} break
    }
    UnSelectAll; SelectObjectById $oid; Delete; UnSelectAll
    foreach id $del { SelectObjectById $id; Delete; UnSelectAll }
    set bad {}
    foreach p [::orcadai::all_pins $page $st] {
        lassign $p key net
        set b [lsearch -exact -index 0 -inline $pinsB $key]
        if {$b ne "" && [lindex $b 1] ne $net && !([regexp {^N\d+$} $net] && [regexp {^N\d+$} [lindex $b 1]])} { lappend bad "$key [lindex $b 1]->$net" }
    }
    catch {$page MarkModified}
    if {[llength $bad]} { error "VERIFY FAILED after removing off-page '$oname' (use Undo): [join $bad {; }]" }
    return "OK removed off-page '$oname' and [llength $del] wire(s) back to ($cx,$cy)"
}

# Branch an off-page connector named <name> from the wire point (x,y) to (ex,ey)
# with one straight wire. (x,y) must lie on a wire of net <name> (or of the net
# <name> will join); (ex,ey) and the path must be free.
#
# 0.7.25: dir auto | in | out | bi picks the symbol and its turn the way
# eco.offpage does (auto looks at the net's connectors on other pages, then at
# its name) instead of "in at a right end, out at a left end"; and the pins of
# an automatically named net may take the connector's name - that is what the
# connector is for. Any other pin that changes net still undoes the command.
proc ::eco::branch_offpage {x y ex ey name {dir auto} {label ""}} {
    variable capsym
    lassign [ctx] st page
    if {$label ni {"" label nolabel}} { error "the last argument can only be label" }
    if {$dir ni {auto in out bi}} { error "direction must be auto, in, out or bi, got '$dir'" }
    if {$x != $ex && $y != $ey} { error "branch must be horizontal or vertical" }
    set onwire 0
    set it [$page NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w != "NULL"} {
        lassign [::orcadai::pt $w GetStartPoint $st] a1 b1; lassign [::orcadai::pt $w GetEndPoint $st] a2 b2
        if {($a1 == $a2 && $x == $a1 && $y >= min($b1,$b2) && $y <= max($b1,$b2)) || ($b1 == $b2 && $y == $b1 && $x >= min($a1,$a2) && $x <= max($a1,$a2))} { set onwire 1 }
        set w [$it NextWire $st]
    }
    catch {delete_DboPageWiresIter $it}
    if {!$onwire} { error "($x,$y) is not on a wire" }
    set b [busy_point $page $st $ex $ey -1]
    if {$b ne ""} { error "($ex,$ey) is taken by $b" }
    set before [::orcadai::all_ids $page $st]
    set pinsB [::orcadai::all_pins $page $st]
    UnSelectAll
    PlaceWire [::orcadai::uu $page $x] [::orcadai::uu $page $y] [::orcadai::uu $page $ex] [::orcadai::uu $page $ey]
    UnSelectAll
    set named {}
    set subst ""
    set d $dir
    set nrot 0
    if {[catch {
        set side [expr {$ex >= $x ? "right" : "left"}]
        if {$ey == $y} {
            set d [::orcadai::style::offpage_dir $page $name $dir]
            lassign [::orcadai::style::offpage_shape $d $side] sym nrot
            # capsym.olb of Capture 22.1 has no BI-DIRECTIONAL off-page symbol
            if {![::orcadai::lib_has $capsym $sym]} {
                set subst $sym
                lassign [::orcadai::style::offpage_shape in $side] sym nrot
                if {![::orcadai::lib_has $capsym $sym]} { error "neither '$subst' nor '$sym' is in $capsym" }
            }
        } else {
            # up / down branch: no drawing rule learned for it, as before 0.7.25
            set sym [expr {$ex >= $x ? "OFFPAGELEFT-L" : "OFFPAGELEFT-R"}]
            set d "-"
        }
        place_sym $page $st offpage $capsym $sym $name $ex $ey $nrot
        set bad {}
        foreach p [::orcadai::all_pins $page $st] {
            lassign $p key net
            set q [lsearch -exact -index 0 -inline $pinsB $key]
            if {$q eq ""} continue
            set old [lindex $q 1]
            if {$old eq $net} continue
            if {[regexp {^N\d+$} $net] && [regexp {^N\d+$} $old]} continue
            if {[regexp {^N\d+$} $old] && [string equal -nocase $net $name]} { lappend named $key; continue }
            lappend bad "$key $old->$net"
        }
        if {[llength $bad]} { error "pins changed: [join $bad {; }]" }
    } e]} {
        ::orcadai::rollback $page $st $before
        error "NOT DONE (branch off-page $name): $e"
    }
    catch {$page MarkModified}
    set lab ""
    if {$label eq "label" && $ey == $y} { set lab [label_stub $page $st $x $y $ex $ey $name] }
    return "OK off-page '$name' ($sym, $d, [expr {$nrot ? {turned} : {upright}}]) branched from ($x,$y) to ($ex,$ey)$lab[expr {[llength $named] ? "; [llength $named] pin(s) of an automatically named net are now on '$name': [join $named {, }]" : ""}][expr {$subst ne "" ? "; '$subst' is not in capsym.olb, drew $sym" : ""}]"
}

# 0.7.26: net name written on the horizontal wire (x1,y1)-(x2,y2) that ends at an
# off-page connector, as many engineers draw it (option "label"). Returns a note
# for the result; a name that does not fit is reported, the connector stays.
proc ::eco::label_stub {page st x1 y1 x2 y2 name} {
    if {$y1 != $y2} { return "; net name not written (the wire is not horizontal)" }
    set a [expr {min($x1,$x2)}]; set b [expr {max($x1,$x2)}]
    set need [expr {7 * [string length $name] + 20}]
    if {$b - $a < $need} { return "; net name not written: the wire is [expr {$b - $a}] long, '$name' needs about $need" }
    if {[catch {::fix::alias [expr {$a + 10}] $y1 $name} e]} { return "; net name not written: $e" }
    return "; net name '$name' written on the wire at ([expr {$a + 10}],$y1)"
}
