# CapReplace.tcl -- OrCAD Capture 22.1 capacitor dielectric replacement
#
# Default rule: every MLCC shall be X7R; when no X7R exists, at least X7S.
# The tool reads the whole design and the approved part cache (cis_cache.tsv,
# the same cache the Claude engine uses), lists every MLCC that is not X7R
# (C0G/NP0 are class 1 and better, they are left alone) with its location
# (page, coordinates, nets, supply voltage) and offers replacement parts of
# the same capacitance:
#   can replace directly   X7R (or X7S when there is no X7R) with the same PCB
#                          Footprint, voltage rating >= and tolerance <= the
#                          current part: chosen automatically
#   needs a decision       only parts with a lower voltage rating, another
#                          footprint, another size or a larger tolerance:
#                          the user chooses (or leaves the part)
#   no replacement         no approved X7R/X7S of that capacitance
# For a lower voltage rating each location is checked against the DC voltage
# found by tracing the netlist (see "supply voltage" below): voltage <=
# rating x derating % (NL options included); only the ones that pass are
# ticked, the user can tick or untick every location.
# Replacing writes Value, Part_Number, Description, Tolerance, Characteristic,
# PCB Footprint, Package, ProcessType and Manufacture_Part_Number of the new
# part on the part (same symbol 11_C_0, connections are not touched). The DSN
# is copied first; nothing is saved.
#
# Started from Tools > Capacitor Replace... or ::capreplace::show
# Loaded by capAutoLoad/zzCapReplaceInit.tcl (source -encoding utf-8), or by
# the Claude engine (captools.tcl) without the menu.

namespace eval ::capreplace {
    variable version 1.0
    variable derate 80
    variable backup 1
    variable cache ""
    variable cacheInfo ""
    variable caps {}          ;# list of capacitor rows (dicts) from the cache
    variable byPn             ;# array pn -> row
    variable groups {}        ;# dict pn -> group
    variable refs             ;# array ref -> dict
    variable inc              ;# array ref -> 0/1 (replace this location)
    variable pageSch
    variable allParts         ;# array ref -> dict value pn pins {{num name net} ...}
    variable netParts         ;# array net -> refs
    variable catOf            ;# array pn -> {Part_Cat Description} for every approved part
    variable traceMemo        ;# array "nl,net" -> {volt path boost}
    variable design ""
    variable props {Part_Number Description Tolerance Characteristic {PCB Footprint} Package ProcessType Manufacture_Part_Number}
    variable status_order {direct-X7R direct-X7S decide keep none unknown}
    variable status_text
    array set status_text {
        direct-X7R "可直接換 X7R"
        direct-X7S "可直接換 X7S"
        decide     "需要決定"
        keep       "保留 X7S（沒有同規格 X7R）"
        none       "沒有 X7R/X7S 替代料"
        unknown    "料號不在核准料號庫"
    }
}

# ------------------------------------------------------------------ helpers

proc ::capreplace::cstr {obj method args} {
    set c [DboTclHelper_sMakeCString]
    $obj $method {*}$args $c
    return [DboTclHelper_sGetConstCharPtr $c]
}

proc ::capreplace::prop {obj name} {
    set c [DboTclHelper_sMakeCString $name]
    set v [DboTclHelper_sMakeCString]
    if {[catch {$obj GetEffectivePropStringValue $c $v}]} { return "" }
    return [DboTclHelper_sGetConstCharPtr $v]
}

proc ::capreplace::set_prop {obj name value} {
    $obj SetEffectivePropStringValue [DboTclHelper_sMakeCString $name] [DboTclHelper_sMakeCString $value]
}

proc ::capreplace::netname {obj st} {
    if {[catch {set n [$obj GetNet $st]}] || $n == "NULL"} { return "" }
    return [cstr $n GetNetName]
}

proc ::capreplace::log {msg} {
    catch {DboState_WriteToSessionLog [DboTclHelper_sMakeCString "CapReplace: $msg"]}
}

proc ::capreplace::design_obj {} {
    if {[catch {set d [GetActivePMDesign]}] || $d eq "" || $d eq "NULL"} {
        error "請先開啟一個設計（No design is open）"
    }
    return $d
}

# dielectric code in a description, "" when none
proc ::capreplace::diel {text} {
    if {[regexp -nocase {\m(X7R|X7S|X7T|X8R|X8L|X6S|X6T|X5R|X5S|X7U|Y5V|Z5U|C0G|COG|NP0|NPO)\M} $text -> d]} {
        set d [string toupper $d]
        return [string map {COG C0G NPO NP0} $d]
    }
    return ""
}

proc ::capreplace::is_class1 {d} { return [expr {$d in {C0G NP0}}] }

# capacitance in pF (rounded), "" when it cannot be read
proc ::capreplace::pf {text} {
    set t [string map {µ u μ u} $text]
    if {[regexp -nocase {([0-9]*\.?[0-9]+)\s*(p|n|u|m)F} $t -> v u]} {
        set m [dict get {p 1 n 1000 u 1000000 m 1000000000} [string tolower $u]]
        return [format %.4g [expr {$v * $m}]]
    }
    return ""
}

proc ::capreplace::volt_of_row {row} {
    foreach t [list [dict get $row Characteristic] [dict get $row Description]] {
        if {[regexp -nocase {([0-9]*\.?[0-9]+)\s*V\M} $t -> v]} { return $v }
    }
    return ""
}

# tolerance as {kind value}: {% 10} or {abs 0.25} ; {} when unknown
proc ::capreplace::tol_of_row {row} {
    set t [dict get $row Tolerance]
    if {[regexp {([0-9]*\.?[0-9]+)\s*%} $t -> v]} { return [list % $v] }
    if {[regexp -nocase {([0-9]*\.?[0-9]+)\s*pF} $t -> v]} { return [list abs $v] }
    return {}
}

proc ::capreplace::size_of_row {row} {
    foreach t [list [dict get $row Package] [dict get $row Description] [dict get $row {PCB Footprint}]] {
        if {[regexp {(01005|0201|0402|0603|0805|1206|1210|1812|2220)} $t -> s]} { return $s }
    }
    return ""
}

# supply voltage named by a net, "" for other nets (+V3.3_SB 3.3, +V1P05 1.05,
# VCC3V3 3.3, +V12 12, +5V 5)
proc ::capreplace::volt_of_net {n} {
    set u [string toupper $n]
    if {[regexp {(?:^|[^A-Z0-9])\+?V([0-9]+)[.P]([0-9]+)} $u -> a b]} { return "$a.$b" }
    if {[regexp {([0-9]+)V([0-9]+)} $u -> a b]} { return "$a.$b" }
    if {[regexp {(?:^|[^A-Z0-9])\+?V([0-9]+)(?:[^0-9.P]|$)} $u -> a]} { return $a }
    if {[regexp {(?:^|[^A-Z0-9])\+?([0-9]+(?:\.[0-9]+)?)V(?:[^0-9]|$)} $u -> a]} { return $a }
    return ""
}

# SMT / DIP from ProcessType or the description
proc ::capreplace::proc_of_row {row} {
    set t "[expr {[dict exists $row ProcessType] ? [dict get $row ProcessType] : ""}] [dict get $row Description]"
    if {[regexp -nocase {\mDIP\M} $t]} { return DIP }
    if {[regexp -nocase {\m(SMT|SMD)\M} $t]} { return SMT }
    return ""
}

proc ::capreplace::is_gnd {n} { return [regexp -nocase {^(0|A?GND\w*|D?GND\w*|PGND\w*|\w*_GND|VSS\w*|GND_\w+)$} $n] }

proc ::capreplace::fmtv {v} { if {$v eq ""} { return "?" }; return "[expr {$v == int($v) ? int($v) : $v}]V" }

# ------------------------------------------------------------------ cache

proc ::capreplace::find_cache {} {
    variable cache
    if {$cache ne "" && [file exists $cache]} { return $cache }
    set l {}
    if {[info exists ::orcadai::db_cache]} { lappend l $::orcadai::db_cache }
    lappend l [file join [file dirname [info script]] cis_cache.tsv] \
        [file join [file dirname [file dirname [info script]]] cis_cache.tsv]
    foreach f $l { if {[file exists $f]} { set cache $f; return $f } }
    error "找不到料號快取 cis_cache.tsv（由 Claude 引擎的 refresh_parts_db 產生）。請在對話框選擇檔案。"
}

proc ::capreplace::load_db {{force 0}} {
    variable caps; variable byPn; variable cacheInfo; variable catOf
    if {[llength $caps] && !$force} { return [llength $caps] }
    set path [find_cache]
    set f [open $path r]
    fconfigure $f -encoding utf-8
    gets $f stamp
    gets $f hdr
    set cols [split $hdr \t]
    foreach need {Part_Number Description Value Tolerance Characteristic Part_Cat {PCB Footprint} Package Cost_USD Manufacture_Part_Number} {
        if {[lsearch -exact $cols $need] < 0} { close $f; error "料號快取缺少欄位 $need：$path" }
    }
    set caps {}
    catch {unset byPn}; array set byPn {}
    catch {unset catOf}; array set catOf {}
    while {[gets $f l] >= 0} {
        set row [dict create]
        foreach c $cols v [split $l \t] { dict set row $c $v }
        set catOf([dict get $row Part_Number]) [list [dict get $row Part_Cat] [dict get $row Description]]
        if {[string first Capacitor [dict get $row Part_Cat]] < 0} continue
        lappend caps $row
        set byPn([dict get $row Part_Number]) $row
    }
    close $f
    set cacheInfo "[file tail $path]：[llength $caps] 顆核准電容（[string trim [string range $stamp 1 end]]）"
    return [llength $caps]
}

proc ::capreplace::sources {row} {
    set n 0
    foreach m [split [string map [list || \x01] [dict get $row Manufacture_Part_Number]] \x01] {
        if {[string trim $m] ne ""} { incr n }
    }
    return $n
}

proc ::capreplace::cost {row} {
    set c [dict get $row Cost_USD]
    if {![string is double -strict $c]} { return 1e9 }
    return $c
}

# ------------------------------------------------------------------ reading

# refs(ref): dict pn value desc fp locs {{page x y} ...} nets {...}
proc ::capreplace::read_design {{progress ""}} {
    variable refs; variable pageSch; variable design; variable allParts; variable netParts; variable traceMemo
    catch {unset refs}; array set refs {}
    catch {unset allParts}; array set allParts {}
    catch {unset netParts}; array set netParts {}
    catch {unset traceMemo}; array set traceMemo {}
    catch {unset pageSch}; array set pageSch {}
    set d [design_obj]
    set design [cstr $d GetName]
    set st [DboState]
    set n 0
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set schname [cstr $sch GetName]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set page [cstr $pg GetName]
            set pageSch($page) $schname
            incr n
            if {$progress ne "" && $n % 10 == 0} { catch {{*}$progress "讀取第 $n 頁"} }
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            while {$inst != "NULL"} {
                set ref [cstr $inst GetReference]
                if {![info exists refs($ref)]} {
                    set refs($ref) [dict create pn [prop $inst Part_Number] value [cstr $inst GetPartValue] \
                        desc [prop $inst Description] fp [prop $inst {PCB Footprint}] tol [prop $inst Tolerance] \
                        ch [prop $inst Characteristic] locs {} nets {}]
                }
                set xy {}
                catch {
                    set p [$inst GetLocation $st]
                    set xy [list [DboTclHelper_sGetCPointX $p] [DboTclHelper_sGetCPointY $p]]
                }
                dict lappend refs($ref) locs [list $page {*}$xy]
                set nets [dict get $refs($ref) nets]
                if {![info exists allParts($ref)]} {
                    set allParts($ref) [dict create value [dict get $refs($ref) value] pn [dict get $refs($ref) pn] pins {}]
                }
                set pl [dict get $allParts($ref) pins]
                set pit2 [$inst NewPinsIter $st]
                set pin [$pit2 NextPin $st]
                while {$pin != "NULL"} {
                    set nn [netname $pin $st]
                    if {$nn ne "" && [lsearch -exact $nets $nn] < 0} { lappend nets $nn }
                    lappend pl [list [cstr $pin GetPinNumber] [cstr $pin GetPinName] $nn]
                    if {$nn ne ""} {
                        if {![info exists netParts($nn)]} { set netParts($nn) {} }
                        if {[lsearch -exact $netParts($nn) $ref] < 0} { lappend netParts($nn) $ref }
                    }
                    set pin [$pit2 NextPin $st]
                }
                dict set allParts($ref) pins $pl
                catch {delete_DboPartInstPinsIter $pit2}
                dict set refs($ref) nets $nets
                set inst [$it NextPartInst $st]
            }
            catch {delete_DboPagePartInstsIter $it}
            set pg [$pit NextPage $st]
        }
        set v [$sit NextView $st]
    }
    return $n
}

# the row describing a design part: the cache row of its part number, or one
# made from the part's own properties when the part number is not approved
proc ::capreplace::row_of_ref {ref} {
    variable refs; variable byPn
    set r $refs($ref)
    set pn [dict get $r pn]
    if {[info exists byPn($pn)]} { return $byPn($pn) }
    return [dict create Part_Number $pn Description [dict get $r desc] Value [dict get $r value] \
        Tolerance [dict get $r tol] Characteristic [dict get $r ch] {PCB Footprint} [dict get $r fp] \
        Package "" Cost_USD "" Manufacture_Part_Number "" Part_Cat ""]
}

# ------------------------------------------------------------------ supply voltage
#
# The DC voltage a capacitor sees is found from the netlist: from each of its
# nets the trace goes through resistors, inductors, beads, fuses, diodes,
# small transistors, jumpers (headers J*) and through the power-path pins of
# ICs (IN / VIN / OUT / VOUT / VBUS / PPxx / SW / LX: eFuses, load switches,
# regulators) until it reaches nets whose name gives a voltage (+V3.3, +V12,
# 5V...). The highest voltage reached is the upper bound. When nothing is
# reached, the supply of an IC on the net (its highest named supply pin) is
# used as the bound. Two values: parts as loaded, and with not-loaded (NL)
# options fitted as well. A path through a boost / buck-boost converter is
# flagged: its output can be higher than its input.

proc ::capreplace::is_nl_value {v} {
    set u [string toupper $v]
    return [expr {[regexp {^(NL|DNP|DNI)} $u] || [string first "NL/" $u] >= 0}]
}

proc ::capreplace::part_kind {ref} {
    variable allParts; variable catOf
    set p $allParts($ref)
    set pn [dict get $p pn]
    set c ""; set d ""
    if {[info exists catOf($pn)]} { lassign $catOf($pn) c d }
    set np [llength [dict get $p pins]]
    if {[string match *Resistor* $c]} { return R }
    foreach k {Bead Inductor Coil Protective Transformer} { if {[string match *$k* $c]} { return L } }
    if {[string match *Diode* $c]} { return D }
    if {[string match *Capacitor* $c]} { return C }
    if {[string match *Header* $c] && [string match -nocase J* $ref] && $np <= 10} { return J }
    if {[string match *Transistor* $c] && $np <= 8} { return Q }
    if {$c eq "" && [regexp {^[A-Z]*R[0-9]+$} $ref]} { return R }
    return IC
}

proc ::capreplace::is_boost {ref} {
    variable allParts; variable catOf
    set pn [dict get $allParts($ref) pn]
    if {![info exists catOf($pn)]} { return 0 }
    return [regexp -nocase {boost|charge pump} [lindex $catOf($pn) 1]]
}

proc ::capreplace::pwr_pin {name} {
    return [regexp -nocase {^(V?IN[0-9]*|V?OUT[0-9]*|VBUS\w*|PA_VBUS\w*|PB_VBUS\w*|PP\w*|SW[0-9]*|LX[0-9]*)$} $name]
}

# nets reached from net n through part ref
proc ::capreplace::through {ref n} {
    variable allParts
    set k [part_kind $ref]
    if {$k eq "C"} { return {} }
    set pins [dict get $allParts($ref) pins]
    set out {}
    if {$k eq "IC"} {
        set on 0
        foreach p $pins { if {[lindex $p 2] eq $n && [pwr_pin [lindex $p 1]]} { set on 1 } }
        if {!$on} { return {} }
        foreach p $pins {
            set m [lindex $p 2]
            if {$m ne "" && $m ne $n && [pwr_pin [lindex $p 1]] && $m ni $out} { lappend out $m }
        }
        return $out
    }
    foreach p $pins {
        set m [lindex $p 2]
        if {$m ne "" && $m ne $n && $m ni $out} { lappend out $m }
    }
    return $out
}

proc ::capreplace::ic_supply {ref} {
    variable allParts
    set best ""; set bn ""
    foreach p [dict get $allParts($ref) pins] {
        set v [volt_of_net [lindex $p 2]]
        if {$v ne "" && ($best eq "" || $v > $best)} { set best $v; set bn [lindex $p 2] }
    }
    return [list $best $bn]
}

# {volt path boost}: volt "" when unknown; path is a readable description
proc ::capreplace::trace_net {net nl} {
    variable netParts; variable allParts; variable traceMemo
    if {[info exists traceMemo($nl,$net)]} { return $traceMemo($nl,$net) }
    if {[is_gnd $net]} { return [set traceMemo($nl,$net) [list 0 GND 0]] }
    set v [volt_of_net $net]
    if {$v ne ""} { return [set traceMemo($nl,$net) [list $v $net 0]] }
    set seen [dict create $net 1]
    set front [list [list $net {} 0]]
    set found {}; set ics {}
    for {set depth 0} {$depth < 6 && [llength $front]} {incr depth} {
        set next {}
        foreach f $front {
            lassign $f n path boost
            if {![info exists netParts($n)]} continue
            foreach r $netParts($n) {
                if {!$nl && [is_nl_value [dict get $allParts($r) value]]} continue
                set tag "$r（[dict get $allParts($r) value]）"
                set k [part_kind $r]
                if {$k eq "IC"} {
                    lassign [ic_supply $r] sv sn
                    if {$sv ne ""} { lappend ics [list $sv [concat $path [list "$tag 的供電 $sn"]] $boost] }
                }
                set b2 [expr {$boost || ($k eq "IC" && [is_boost $r])}]
                foreach m [through $r $n] {
                    if {[dict exists $seen $m] || [is_gnd $m]} continue
                    dict set seen $m 1
                    set step [concat $path [list "$tag → $m"]]
                    set vm [volt_of_net $m]
                    if {$vm ne ""} { lappend found [list $vm $step $b2] } else { lappend next [list $m $step $b2] }
                }
            }
        }
        set front $next
    }
    set best {}
    foreach x [expr {[llength $found] ? $found : $ics}] {
        if {![llength $best] || [lindex $x 0] > [lindex $best 0]} { set best $x }
    }
    if {![llength $best]} { return [set traceMemo($nl,$net) [list "" "" 0]] }
    set txt [join [lindex $best 1] "，"]
    if {![llength $found]} { append txt "（IC 供電上限）" }
    return [set traceMemo($nl,$net) [list [lindex $best 0] $txt [lindex $best 2]]]
}

# dict for a location: v (bound, NL options included), v0 (as loaded),
# unknown (nets without a voltage), boost 0/1, why (text)
proc ::capreplace::rail_info {ref} {
    variable refs
    set v ""; set v0 ""; set unknown {}; set boost 0; set why {}
    foreach n [dict get $refs($ref) nets] {
        lassign [trace_net $n 0] a pa ba
        lassign [trace_net $n 1] b pb bb
        # the bound with NL options is never below the bound as loaded
        if {$a ne "" && ($b eq "" || $a > $b)} { set b $a; set pb $pa; set bb $ba }
        if {$b eq ""} { lappend unknown $n; continue }
        if {$a ne "" && ($v0 eq "" || $a > $v0)} { set v0 $a }
        if {$v eq "" || $b > $v} { set v $b }
        if {$ba || $bb} { set boost 1 }
        if {$pb ne $n && $pb ne "GND"} {
            set t "$n：[fmtv $b]（$pb）"
            if {$a ne $b} { set t "$n：上件 [fmtv $a]，含 NL 選配 [fmtv $b]（$pb）" }
            lappend why $t
        }
    }
    return [dict create v $v v0 $v0 unknown $unknown boost $boost why [join $why "；"]]
}

# the voltage bound of a location, "" when no net gives one
proc ::capreplace::rail_of {ref} { return [dict get [rail_info $ref] v] }

# ------------------------------------------------------------------ analysis

# problems of candidate c against original o: list of {code text}
proc ::capreplace::flags {c o} {
    set out {}
    set dc [diel [dict get $c Description]]
    if {$dc eq "X7S"} { lappend out [list x7s "X7S"] }
    set sc [size_of_row $c]; set so [size_of_row $o]
    if {$sc ne "" && $so ne "" && $sc ne $so} {
        lappend out [list size "尺寸不同 $sc（原 $so）"]
    } elseif {![string equal -nocase [dict get $c {PCB Footprint}] [dict get $o {PCB Footprint}]]} {
        lappend out [list fp "footprint 不同 [dict get $c {PCB Footprint}]（原 [dict get $o {PCB Footprint}]）"]
    }
    set pc [proc_of_row $c]; set po [proc_of_row $o]
    if {$pc ne "" && $po ne "" && $pc ne $po} { lappend out [list proc "製程不同 $pc（原 $po）"] }
    set vc [volt_of_row $c]; set vo [volt_of_row $o]
    if {$vc ne "" && $vo ne "" && $vc < $vo} { lappend out [list volt "耐壓較低 [fmtv $vc]（原 [fmtv $vo]）"] }
    set tc [tol_of_row $c]; set to [tol_of_row $o]
    if {[llength $tc] && [llength $to]} {
        if {[lindex $tc 0] ne [lindex $to 0] || [lindex $tc 1] > [lindex $to 1]} {
            lappend out [list tol "誤差較大 [dict get $c Tolerance]（原 [dict get $o Tolerance]）"]
        }
    }
    return $out
}

proc ::capreplace::direct {fl} {
    foreach f $fl { if {[lindex $f 0] ne "x7s"} { return 0 } }
    return 1
}

# candidates for original row o, best first: {row flags}
proc ::capreplace::candidates {o} {
    variable caps
    set p [pf [dict get $o Value]]
    if {$p eq ""} { set p [pf [dict get $o Description]] }
    if {$p eq ""} { return {} }
    set od [diel [dict get $o Description]]
    set so [size_of_row $o]
    set out {}
    foreach c $caps {
        set dc [diel [dict get $c Description]]
        if {$dc ni {X7R X7S}} continue
        if {$od eq "X7S" && $dc ne "X7R"} continue
        if {[dict get $c Part_Number] eq [dict get $o Part_Number]} continue
        set q [pf [dict get $c Value]]
        if {$q eq ""} { set q [pf [dict get $c Description]] }
        if {$q ne $p} continue
        set fl [flags $c $o]
        set codes [lmap f $fl {lindex $f 0}]
        # sort key: direct first, X7R before X7S, same size, fewer problems,
        # more sources, cheaper
        set key [list [expr {[direct $fl] ? 0 : 1}] [expr {"proc" in $codes ? 1 : 0}] [expr {$dc eq "X7R" ? 0 : 1}] \
            [expr {"size" in $codes ? 1 : 0}] [llength $fl] [expr {-[sources $c]}] [cost $c]]
        lappend out [list $key $c $fl]
    }
    set out [lsort -index 0 -command ::capreplace::cmpkey $out]
    return [lmap x [lrange $out 0 29] {lrange $x 1 2}]
}

proc ::capreplace::cmpkey {a b} {
    foreach x $a y $b {
        if {$x < $y} { return -1 }
        if {$x > $y} { return 1 }
    }
    return 0
}

# groups: dict pn -> dict row refs status cands choice
proc ::capreplace::analyse {{progress ""}} {
    variable refs; variable groups; variable inc
    load_db
    read_design $progress
    set groups [dict create]
    catch {unset inc}; array set inc {}
    foreach ref [lsort -dictionary [array names refs]] {
        set r $refs($ref)
        set row [row_of_ref $ref]
        set isCap [expr {[string first Capacitor [dict get $row Part_Cat]] >= 0}]
        set d [diel [dict get $row Description]]
        if {!$isCap} {
            # not an approved capacitor part number: a C-reference with a
            # capacitance value and an MLCC description or dielectric
            if {![regexp {^C\d} $ref] || [pf [dict get $r value]] eq ""} continue
            if {$d eq "" && ![string match -nocase *MLCC* [dict get $row Description]]} continue
        }
        if {$d eq "" || $d eq "X7R" || [is_class1 $d]} continue
        set pn [dict get $r pn]
        if {![dict exists $groups $pn]} { dict set groups $pn [dict create row $row refs {} known $isCap] }
        dict set groups $pn refs [linsert [dict get $groups $pn refs] end $ref]
    }
    dict for {pn g} $groups {
        set row [dict get $g row]
        set cands [candidates $row]
        set d [diel [dict get $row Description]]
        set choice ""
        set best ""
        foreach c $cands { if {[direct [lindex $c 1]]} { set best $c; break } }
        if {![dict get $g known]} {
            set status unknown
        } elseif {$best ne ""} {
            set status direct-[diel [dict get [lindex $best 0] Description]]
            set choice [dict get [lindex $best 0] Part_Number]
        } elseif {$d eq "X7S"} {
            set status keep
        } elseif {[llength $cands]} {
            set status decide
        } else {
            set status none
        }
        dict set groups $pn cands $cands
        dict set groups $pn status $status
        dict set groups $pn choice $choice
        auto_tick $pn
    }
    return [dict size $groups]
}

proc ::capreplace::cand_row {pn cpn} {
    variable groups
    foreach c [dict get $groups $pn cands] {
        if {[dict get [lindex $c 0] Part_Number] eq $cpn} { return $c }
    }
    return ""
}

# per location: can the chosen part be used there? {ok text}
proc ::capreplace::loc_check {pn ref} {
    variable groups; variable derate
    set cpn [dict get $groups $pn choice]
    if {$cpn eq ""} { return [list 0 ""] }
    set c [cand_row $pn $cpn]
    set row [lindex $c 0]
    set vc [volt_of_row $row]
    set ri [rail_info $ref]
    set rail [dict get $ri v]
    set lim [expr {$vc eq "" ? "" : $vc * $derate / 100.0}]
    set codes [lmap f [lindex $c 1] {lindex $f 0}]
    set note ""
    if {[llength [dict get $ri unknown]]} { set note "[join [dict get $ri unknown] /] 追不到電壓" }
    if {"volt" ni $codes} {
        if {$rail ne "" && $lim ne "" && $rail > $lim} {
            return [list 1 "注意：電壓上限 [fmtv $rail] 超過新料耐壓 [fmtv $vc] 的 ${derate}%（耐壓不比原料低）"]
        }
        return [list 1 $note]
    }
    if {$rail eq ""} { return [list 0 "電壓不明，請確認（新料耐壓 [fmtv $vc]）"] }
    if {[dict get $ri boost]} { return [list 0 "路徑經過升壓轉換器，電壓可能高於 [fmtv $rail]，請確認"] }
    if {[llength [dict get $ri unknown]]} { return [list 0 "$note，已知部分 [fmtv $rail]，請確認"] }
    if {$rail <= $lim} {
        return [list 1 "電壓上限 [fmtv $rail] ≤ 新料耐壓 [fmtv $vc] × ${derate}%"]
    }
    set v0 [dict get $ri v0]
    if {$v0 ne "" && $v0 <= $lim} {
        return [list 0 "上件時 [fmtv $v0]，但 NL 選配會到 [fmtv $rail]，超過新料耐壓 [fmtv $vc] 的 ${derate}%"]
    }
    return [list 0 "電壓上限 [fmtv $rail] 超過新料耐壓 [fmtv $vc] 的 ${derate}%"]
}

proc ::capreplace::auto_tick {pn} {
    variable groups; variable inc
    foreach ref [dict get $groups $pn refs] {
        set inc($ref) [lindex [loc_check $pn $ref] 0]
    }
}

proc ::capreplace::set_choice {pn cpn} {
    variable groups
    if {$cpn ne "" && [cand_row $pn $cpn] eq ""} { error "$cpn 不是 $pn 的候選料" }
    dict set groups $pn choice $cpn
    auto_tick $pn
}

proc ::capreplace::loc_text {ref} {
    variable refs
    set l {}
    foreach x [dict get $refs($ref) locs] {
        lassign $x page px py
        if {$px ne ""} { lappend l "$page ($px,$py)" } else { lappend l $page }
    }
    return [join $l "; "]
}

proc ::capreplace::nets_text {ref} {
    variable refs
    return [join [dict get $refs($ref) nets] " / "]
}

# rows of the location list: one per location, for the dialog and the export
proc ::capreplace::list_rows {} {
    variable groups; variable refs; variable inc; variable status_text; variable status_order
    set out {}
    foreach s $status_order {
        dict for {pn g} $groups {
            if {[dict get $g status] ne $s} continue
            set row [dict get $g row]
            set cpn [dict get $g choice]
            set c [expr {$cpn eq "" ? "" : [cand_row $pn $cpn]}]
            foreach ref [dict get $g refs] {
                lassign [loc_check $pn $ref] ok why
                set rail [rail_of $ref]
                set ri [rail_info $ref]
                set rt [expr {$rail eq "" ? "" : [fmtv $rail]}]
                if {$rail ne "" && [dict get $ri v0] ne $rail} { append rt "（上件 [fmtv [dict get $ri v0]]）" }
                lappend out [list $ref [loc_text $ref] [nets_text $ref] $rt [dict get $ri why] \
                    [diel [dict get $row Description]] $pn [dict get $row Description] [dict get $row {PCB Footprint}] \
                    $status_text($s) $cpn [expr {$c eq "" ? "" : [dict get [lindex $c 0] Description]}] \
                    [expr {$c eq "" ? "" : [join [lmap f [lindex $c 1] {lindex $f 1}] "、"]}] \
                    $why [expr {$cpn ne "" && $inc($ref) ? "換" : "不換"}]]
            }
        }
    }
    return $out
}

proc ::capreplace::summary {} {
    variable groups; variable status_text; variable status_order; variable inc
    set nref [dict create]; set npn [dict create]
    dict for {pn g} $groups {
        dict incr npn [dict get $g status]
        dict incr nref [dict get $g status] [llength [dict get $g refs]]
    }
    set l {}
    set total 0
    foreach s $status_order {
        if {![dict exists $npn $s]} continue
        lappend l "$status_text($s)：[dict get $nref $s] 顆（[dict get $npn $s] 種料號）"
        incr total [dict get $nref $s]
    }
    set go 0
    dict for {pn g} $groups {
        if {[dict get $g choice] eq ""} continue
        foreach ref [dict get $g refs] { if {$inc($ref)} { incr go } }
    }
    return [list $total $go [join $l "\n"]]
}

# ------------------------------------------------------------------ export

proc ::capreplace::export {path} {
    variable design
    set headers {RefDes {位置（頁面 座標）} 網路 電壓上限 {電壓依據（netlist 追蹤）} 材質 目前料號 目前描述 "PCB Footprint" 結果 換成料號 新料描述 新料的差異 位置判斷 動作}
    set rows [list_rows]
    if {[string tolower [file extension $path]] eq ".xlsx" && [info commands ::pinlist::write_xlsx] ne ""} {
        set s1 [dict create name "非X7R電容" headers $headers widths {9 34 34 10 60 7 14 44 14 22 14 44 36 36 7} \
            rows $rows freeze B2 wrapCols {4}]
        set g {}
        variable groups; variable status_text
        dict for {pn gr} $groups {
            set row [dict get $gr row]
            set cl {}
            foreach c [lrange [dict get $gr cands] 0 5] {
                set r [lindex $c 0]
                set t [join [lmap f [lindex $c 1] {lindex $f 1}] "、"]
                lappend cl "[dict get $r Part_Number] [dict get $r Description] [dict get $r {PCB Footprint}][expr {$t eq "" ? "" : " — $t"}]"
            }
            lappend g [list $pn [dict get $row Description] [dict get $row {PCB Footprint}] [llength [dict get $gr refs]] \
                $status_text([dict get $gr status]) [dict get $gr choice] [join $cl \n]]
        }
        set s2 [dict create name "依料號" headers {目前料號 目前描述 "PCB Footprint" 數量 結果 換成料號 "候選料（最好的在前）"} \
            widths {14 44 14 7 24 14 110} rows $g freeze B2 wrapCols {6}]
        ::pinlist::write_xlsx $path [list $s1 $s2]
        return $path
    }
    if {[string tolower [file extension $path]] ne ".csv"} { set path "[file rootname $path].csv" }
    set f [open $path w]
    fconfigure $f -encoding utf-8
    puts -nonewline $f \uFEFF
    set q {x {return "\"[string map {\" \"\"} $x]\""}}
    puts $f [join [lmap h $headers {apply $q $h}] ,]
    foreach r $rows { puts $f [join [lmap x $r {apply $q $x}] ,] }
    close $f
    return $path
}

# ------------------------------------------------------------------ replace

proc ::capreplace::backup_dsn {path} {
    if {![file exists $path]} { error "找不到設計檔 $path，無法備份" }
    set copy "[file rootname $path]_before_capreplace_[clock format [clock seconds] -format %Y%m%d_%H%M%S][file extension $path]"
    file copy -force $path $copy
    return $copy
}

proc ::capreplace::is_modified {} {
    set m 0
    catch {set m [[design_obj] IsModified]}
    return [expr {$m ? 1 : 0}]
}

# the ticked locations of every group with a choice: {ref oldpn newpn}
proc ::capreplace::plan {} {
    variable groups; variable inc
    set out {}
    dict for {pn g} $groups {
        set cpn [dict get $g choice]
        if {$cpn eq ""} continue
        foreach ref [dict get $g refs] { if {$inc($ref)} { lappend out [list $ref $pn $cpn] } }
    }
    return $out
}

# items: {ref newpn} ... ; returns dict done failed backup report
proc ::capreplace::replace_parts {items dobackup} {
    variable byPn; variable props
    load_db
    set d [design_obj]
    set path [cstr $d GetName]
    set want [dict create]
    foreach it $items {
        lassign $it ref npn
        if {![info exists byPn($npn)]} { error "$npn 不是料號庫裡的核准電容" }
        dict set want $ref $npn
    }
    set bk ""
    if {$dobackup} { set bk [backup_dsn $path] }
    set st [DboState]
    set seen [dict create]
    set failed {}
    set report {}
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set page [cstr $pg GetName]
            set hit 0
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            while {$inst != "NULL"} {
                set ref [cstr $inst GetReference]
                if {[dict exists $want $ref]} {
                    set npn [dict get $want $ref]
                    set row $byPn($npn)
                    set old [prop $inst Part_Number]
                    set e ""
                    if {[catch {
                        set nval [keep_nl [prop $inst Value] [dict get $row Value]]
                        set_prop $inst Value $nval
                        foreach k $props {
                            if {[dict exists $row $k] && [dict get $row $k] ne ""} { set_prop $inst $k [dict get $row $k] }
                        }
                        catch {$inst MarkModified}
                    } e]} {
                        lappend failed "$ref（$page）：$e"
                    } elseif {[prop $inst Part_Number] ne $npn} {
                        lappend failed "$ref（$page）：Part_Number 讀回來是 [prop $inst Part_Number]"
                    } else {
                        if {![dict exists $seen $ref]} { lappend report [list $ref $page $old $npn $nval] }
                        dict set seen $ref 1
                        set hit 1
                    }
                }
                set inst [$it NextPartInst $st]
            }
            catch {delete_DboPagePartInstsIter $it}
            if {$hit} { catch {$pg MarkModified} }
            set pg [$pit NextPage $st]
        }
        set v [$sit NextView $st]
    }
    catch {$d MarkModified}
    mark_for_save $d
    dict for {ref npn} $want { if {![dict exists $seen $ref]} { lappend failed "$ref：設計裡找不到" } }
    log "replaced [dict size $seen] part(s), [llength $failed] failed, backup $bk"
    return [dict create done [dict size $seen] failed $failed backup $bk report $report]
}

# Property edits on pages that are not open in an editor are only written by
# File > Save when the whole design is marked for save (as NetRename and
# PageTool do); without this only the active page's edits reach the DSN.
proc ::capreplace::mark_for_save {d} {
    set st [DboState]
    catch {
        set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
        set v [$sit NextView $st]
        while {$v != "NULL"} { catch {[DboViewToDboSchematic $v] MarkModified}; set v [$sit NextView $st] }
    }
    DboSession_MarkAllLibForSave $::DboSession_s_pDboSession $d
}

# A not-loaded marking (NL/1uF, DNP_10K, NL ...) on the old Value is kept on
# the new one: NL/<new value>.
proc ::capreplace::keep_nl {old new} {
    if {![is_nl_value $old]} { return $new }
    set i [string first "NL/" [string toupper $old]]
    if {$i >= 0} { return "[string range $old 0 [expr {$i + 2}]]$new" }
    if {[regexp -nocase {^(NL|DNP|DNI)$} [string trim $old]]} { return $old }
    if {[regexp -nocase {^((?:NL|DNP|DNI)[/_ -]?)} $old -> pre]} { return "$pre$new" }
    return "NL/$new"
}

# The value without its NL marking ("NL/1uF" -> "1uF"); "" when the value is only "NL".
proc ::capreplace::strip_nl {v} {
    set i [string first "NL/" [string toupper $v]]
    if {$i >= 0} { return "[string range $v 0 [expr {$i - 1}]][string range $v [expr {$i + 3}] end]" }
    if {[regexp -nocase {^(?:NL|DNP|DNI)[/_ -]?(.*)$} $v -> rest]} { return $rest }
    return $v
}

# Mark parts not loaded (mode add: Value -> NL/<value>) or loaded again
# (mode remove: NL/<value> -> <value>). Only Value is written.
# returns dict done skipped failed report {ref page old new}
proc ::capreplace::set_nl {refs mode} {
    if {$mode ni {add remove}} { error "mode must be add or remove" }
    set d [design_obj]
    set want [dict create]
    foreach r $refs { dict set want $r 1 }
    set st [DboState]
    set seen [dict create]
    set failed {}; set skipped {}; set report {}
    set sit [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$sit NextView $st]
    while {$v != "NULL"} {
        set sch [DboViewToDboSchematic $v]
        set pit [$sch NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg != "NULL"} {
            set page [cstr $pg GetName]
            set hit 0
            set it [$pg NewPartInstsIter $st]
            set inst [$it NextPartInst $st]
            while {$inst != "NULL"} {
                set ref [cstr $inst GetReference]
                if {[dict exists $want $ref] && ![dict exists $seen $ref]} {
                    dict set seen $ref 1
                    set old [prop $inst Value]
                    if {$mode eq "add"} {
                        set new [expr {[is_nl_value $old] ? $old : "NL/$old"}]
                    } else {
                        set new [expr {[is_nl_value $old] ? [strip_nl $old] : $old}]
                        if {$new eq ""} { lappend failed "$ref（$page）：Value 只有 '$old'，去掉 NL 後沒有容值"; set inst [$it NextPartInst $st]; continue }
                    }
                    if {$new eq $old} {
                        lappend skipped "$ref ($old)"
                    } elseif {[catch {set_prop $inst Value $new; catch {$inst MarkModified}} e]} {
                        lappend failed "$ref（$page）：$e"
                    } elseif {[prop $inst Value] ne $new} {
                        lappend failed "$ref（$page）：Value 讀回來是 [prop $inst Value]"
                    } else {
                        lappend report [list $ref $page $old $new]
                        set hit 1
                    }
                }
                set inst [$it NextPartInst $st]
            }
            catch {delete_DboPagePartInstsIter $it}
            if {$hit} { catch {$pg MarkModified} }
            set pg [$pit NextPage $st]
        }
        set v [$sit NextView $st]
    }
    if {[llength $report]} { catch {$d MarkModified}; mark_for_save $d }
    dict for {ref x} $want { if {![dict exists $seen $ref]} { lappend failed "$ref：設計裡找不到" } }
    log "set_nl $mode: [llength $report] changed, [llength $skipped] unchanged, [llength $failed] failed"
    return [dict create done [llength $report] skipped $skipped failed $failed report $report]
}

# ------------------------------------------------------------------ dialog

proc ::capreplace::show {args} {
    if {[catch {package require Tk 8.6} e]} { log "Tk is not available: $e"; return }
    update
    catch {wm withdraw .}
    set w .capreplace
    if {[winfo exists $w]} { front; return }
    toplevel $w
    wm title $w "電容換料 Capacitor Replace $::capreplace::version（X7R，沒有至少 X7S）"
    catch {wm attributes $w -toolwindow 1}
    set f [ttk::frame $w.f -padding 10]
    pack $f -fill both -expand 1

    ttk::label $f.design -text "" -font {TkDefaultFont 10 bold}
    grid $f.design -row 0 -column 0 -columnspan 2 -sticky w
    ttk::frame $f.top
    ttk::button $f.top.read -text "讀取設計" -command ::capreplace::read_all
    ttk::label $f.top.dl -text "   耐壓降額："
    ttk::spinbox $f.top.der -from 30 -to 100 -increment 5 -width 5 -textvariable ::capreplace::derate -command ::capreplace::rederate
    ttk::label $f.top.dl2 -text "%（netlist 追到的電壓上限 ≤ 新料耐壓 × 此比例才自動勾選）"
    ttk::button $f.top.cache -text "選擇料號快取…" -command ::capreplace::pick_cache
    pack $f.top.read $f.top.dl $f.top.der $f.top.dl2 -side left
    pack $f.top.cache -side right
    grid $f.top -row 1 -column 0 -columnspan 2 -sticky ew -pady {6 4}
    bind $f.top.der <Return> ::capreplace::rederate
    bind $f.top.der <FocusOut> ::capreplace::rederate

    ttk::label $f.sum -text "按「讀取設計」開始。" -justify left
    grid $f.sum -row 2 -column 0 -columnspan 2 -sticky w -pady {0 4}

    ttk::panedwindow $f.pw -orient vertical
    grid $f.pw -row 3 -column 0 -columnspan 2 -sticky nsew

    #料號群組
    set g [ttk::labelframe $f.pw.g -text "1. 非 X7R 的電容料號（選一行）" -padding 4]
    ttk::treeview $g.t -columns {desc fp n status choice} -show {tree headings} -selectmode browse -height 9
    $g.t heading #0 -text "目前料號"
    foreach {c t wd} {desc 目前描述 330 fp "PCB Footprint" 120 n 數量 50 status 結果 190 choice 換成 260} {
        $g.t heading $c -text $t; $g.t column $c -width $wd -stretch [expr {$c in {desc choice}}]
    }
    $g.t column #0 -width 120 -stretch 0
    $g.t tag configure direct -background "#e2f3e2"
    $g.t tag configure decide -background "#fff3cd"
    $g.t tag configure none -background "#f8d7da"
    $g.t tag configure keep -background "#e3ecf7"
    ttk::scrollbar $g.sb -command [list $g.t yview]
    $g.t configure -yscrollcommand [list $g.sb set]
    pack $g.sb -side right -fill y
    pack $g.t -fill both -expand 1
    $f.pw add $g -weight 2
    bind $g.t <<TreeviewSelect>> ::capreplace::on_group

    # 候選料
    set c [ttk::labelframe $f.pw.c -text "2. 候選料（雙擊選用；最上面是最好的）" -padding 4]
    ttk::treeview $c.t -columns {desc fp src cost flags} -show {tree headings} -selectmode browse -height 6
    $c.t heading #0 -text "料號"
    foreach {col t wd} {desc 描述 330 fp "PCB Footprint" 120 src 來源數 55 cost "成本 USD" 70 flags 與目前料號的差異 330} {
        $c.t heading $col -text $t; $c.t column $col -width $wd -stretch [expr {$col in {desc flags}}]
    }
    $c.t column #0 -width 130 -stretch 0
    $c.t tag configure direct -foreground "#176317"
    $c.t tag configure warn -foreground "#9a5b00"
    ttk::scrollbar $c.sb -command [list $c.t yview]
    $c.t configure -yscrollcommand [list $c.sb set]
    ttk::frame $c.b
    ttk::button $c.b.use -text "選用這顆" -command ::capreplace::use_cand
    ttk::button $c.b.none -text "這個料號不換" -command ::capreplace::no_cand
    pack $c.b.use $c.b.none -side top -fill x -pady {0 4}
    pack $c.b -side right -fill y -padx {6 0}
    pack $c.sb -side right -fill y
    pack $c.t -fill both -expand 1
    $f.pw add $c -weight 1
    bind $c.t <Double-1> ::capreplace::use_cand

    # 位置
    set l [ttk::labelframe $f.pw.l -text "3. 位置（點勾選欄切換換／不換；雙擊開啟該頁）" -padding 4]
    ttk::treeview $l.t -columns {go loc nets rail why src} -show {tree headings} -selectmode extended -height 8
    $l.t heading #0 -text "RefDes"
    foreach {col t wd} {go 換 40 loc "頁面（座標）" 260 nets 網路 240 rail 電壓上限 110 why 判斷 300 src "電壓依據（netlist）" 420} {
        $l.t heading $col -text $t; $l.t column $col -width $wd -stretch [expr {$col in {loc nets why src}}]
    }
    $l.t column #0 -width 80 -stretch 0
    $l.t column go -anchor center
    $l.t tag configure off -foreground "#888"
    ttk::scrollbar $l.sb -command [list $l.t yview]
    $l.t configure -yscrollcommand [list $l.sb set]
    ttk::frame $l.b
    ttk::button $l.b.all -text "全部勾選" -command {::capreplace::tick_all 1}
    ttk::button $l.b.no -text "全部不勾" -command {::capreplace::tick_all 0}
    ttk::button $l.b.auto -text "依電壓自動勾選" -command ::capreplace::tick_auto
    ttk::button $l.b.sel -text "切換選取的" -command ::capreplace::tick_sel
    pack $l.b.all $l.b.no $l.b.auto $l.b.sel -side top -fill x -pady {0 4}
    pack $l.b -side right -fill y -padx {6 0}
    pack $l.sb -side right -fill y
    pack $l.t -fill both -expand 1
    $f.pw add $l -weight 2
    bind $l.t <Button-1> {::capreplace::on_loc_click %x %y}
    bind $l.t <Double-1> ::capreplace::jump
    bind $l.t <space> ::capreplace::tick_sel

    ttk::checkbutton $f.bk -text "換料前備份設計檔（複製到同一資料夾，檔名加 _before_capreplace_日期時間）" -variable ::capreplace::backup
    grid $f.bk -row 4 -column 0 -columnspan 2 -sticky w -pady {6 0}
    ttk::frame $f.btn
    ttk::button $f.btn.exp -text "匯出清單…" -command ::capreplace::do_export -state disabled
    ttk::button $f.btn.run -text "換料" -command ::capreplace::run -state disabled
    ttk::button $f.btn.close -text "關閉" -command [list destroy $w]
    pack $f.btn.exp $f.btn.run -side left -padx {0 6}
    pack $f.btn.close -side right
    grid $f.btn -row 5 -column 0 -columnspan 2 -sticky ew -pady {6 0}
    ttk::label $f.hint -text "換料只改料號相關屬性（Value、Part_Number、Description、PCB Footprint…），不動接線，也不會自動存檔。要復原：關閉設計選「不存檔」，或用備份檔。footprint 或尺寸不同的料，Layout 要重新擺件。" -foreground "#555" -wraplength 1100 -justify left
    grid $f.hint -row 6 -column 0 -columnspan 2 -sticky w -pady {4 0}
    grid columnconfigure $f 0 -weight 1
    grid rowconfigure $f 3 -weight 1

    if {![catch {design_obj} d]} { $f.design configure -text "設計：[file tail [cstr $d GetName]]" }
    update idletasks
    wm minsize $w 900 620
    wm geometry $w 1250x860
    front
}

proc ::capreplace::front {} {
    set w .capreplace
    catch {wm deiconify $w; raise $w; wm attributes $w -topmost 1; focus -force $w}
    after 300 [list catch [list wm attributes $w -topmost 0]]
}

proc ::capreplace::progress {msg} {
    catch {.capreplace.f.sum configure -text $msg; update}
}

proc ::capreplace::pick_cache {} {
    variable cache; variable caps
    set p [tk_getOpenFile -parent .capreplace -title "料號快取 cis_cache.tsv" -filetypes {{"TSV" .tsv} {"All" *}}]
    if {$p eq ""} return
    set cache $p
    set caps {}
    read_all
}

proc ::capreplace::read_all {} {
    set f .capreplace.f
    if {[catch {analyse ::capreplace::progress} e]} {
        tk_messageBox -parent .capreplace -icon error -title "電容換料" -message $e
        progress "讀取失敗：$e"
        return
    }
    $f.design configure -text "設計：[file tail $::capreplace::design]　　料號快取：$::capreplace::cacheInfo"
    fill_groups
    $f.btn.exp configure -state normal
    update_sum
    front
}

proc ::capreplace::update_sum {} {
    lassign [summary] total go text
    set f .capreplace.f
    if {$total == 0} {
        $f.sum configure -text "全部 MLCC 都已經是 X7R（或 C0G/NP0），不用換。"
        $f.btn.run configure -state disabled
        return
    }
    $f.sum configure -text "非 X7R 的 MLCC 共 $total 顆：\n$text\n目前勾選要換：$go 顆"
    $f.btn.run configure -state [expr {$go ? "normal" : "disabled"}]
}

proc ::capreplace::fill_groups {} {
    variable groups; variable status_text; variable status_order
    set t .capreplace.f.pw.g.t
    set sel [$t focus]
    $t delete [$t children {}]
    foreach s $status_order {
        dict for {pn g} $groups {
            if {[dict get $g status] ne $s} continue
            set row [dict get $g row]
            set ch [dict get $g choice]
            set cht ""
            if {$ch ne ""} { set cht "$ch [dict get [lindex [cand_row $pn $ch] 0] Description]" }
            set tag [expr {[string match direct* $s] ? "direct" : ($s eq "unknown" ? "none" : $s)}]
            $t insert {} end -id $pn -text $pn -tags $tag \
                -values [list [dict get $row Description] [dict get $row {PCB Footprint}] [llength [dict get $g refs]] $status_text($s) $cht]
        }
    }
    if {$sel ne "" && [$t exists $sel]} { $t selection set $sel; $t focus $sel; $t see $sel } \
    elseif {[llength [$t children {}]]} { set x [lindex [$t children {}] 0]; $t selection set $x; $t focus $x }
}

proc ::capreplace::cur {} {
    set t .capreplace.f.pw.g.t
    set pn [$t focus]
    if {$pn eq "" || ![dict exists $::capreplace::groups $pn]} { return "" }
    return $pn
}

proc ::capreplace::on_group {} {
    variable groups
    set pn [cur]
    set c .capreplace.f.pw.c.t
    $c delete [$c children {}]
    if {$pn eq ""} return
    set ch [dict get $groups $pn choice]
    foreach x [dict get $groups $pn cands] {
        lassign $x r fl
        set id [dict get $r Part_Number]
        set ft [join [lmap f $fl {lindex $f 1}] "、"]
        if {$ft eq ""} { set ft "同規格" }
        $c insert {} end -id $id -text [expr {$id eq $ch ? "✔ $id" : $id}] -tags [expr {[direct $fl] ? "direct" : "warn"}] \
            -values [list [dict get $r Description] [dict get $r {PCB Footprint}] [sources $r] [dict get $r Cost_USD] $ft]
    }
    if {![llength [dict get $groups $pn cands]]} {
        $c insert {} end -id __none -text "（無）" -values [list "料號庫沒有同容值的 X7R/X7S 核准料，需要另開新料或改設計" "" "" "" ""]
    }
    fill_locs
}

proc ::capreplace::fill_locs {} {
    variable groups; variable inc
    set pn [cur]
    set l .capreplace.f.pw.l.t
    $l delete [$l children {}]
    if {$pn eq ""} return
    set has [expr {[dict get $groups $pn choice] ne ""}]
    foreach ref [dict get $groups $pn refs] {
        lassign [loc_check $pn $ref] ok why
        set ri [rail_info $ref]
        set rail [dict get $ri v]
        set rt [expr {$rail eq "" ? "?" : [fmtv $rail]}]
        if {$rail ne "" && [dict get $ri v0] ne $rail} { append rt "（上件 [fmtv [dict get $ri v0]]）" }
        if {[dict get $ri boost]} { append rt " ↑" }
        set go [expr {!$has ? "—" : ($inc($ref) ? "☑" : "☐")}]
        $l insert {} end -id $ref -text $ref -tags [expr {$has && $inc($ref) ? "" : "off"}] \
            -values [list $go [loc_text $ref] [nets_text $ref] $rt $why [dict get $ri why]]
    }
}

proc ::capreplace::use_cand {} {
    set pn [cur]
    set id [.capreplace.f.pw.c.t focus]
    if {$pn eq "" || $id eq "" || $id eq "__none"} return
    set_choice $pn $id
    fill_groups
    on_group
    update_sum
}

proc ::capreplace::no_cand {} {
    set pn [cur]
    if {$pn eq ""} return
    set_choice $pn ""
    fill_groups
    on_group
    update_sum
}

proc ::capreplace::rederate {} {
    variable groups; variable derate
    if {![string is double -strict $derate] || $derate <= 0} { set derate 80 }
    dict for {pn g} $groups { auto_tick $pn }
    catch { fill_locs; update_sum }
}

proc ::capreplace::tick_all {v} {
    variable groups; variable inc
    set pn [cur]
    if {$pn eq "" || [dict get $groups $pn choice] eq ""} return
    foreach ref [dict get $groups $pn refs] { set inc($ref) $v }
    fill_locs; update_sum
}

proc ::capreplace::tick_auto {} {
    set pn [cur]
    if {$pn eq ""} return
    auto_tick $pn
    fill_locs; update_sum
}

proc ::capreplace::tick_sel {} {
    variable groups; variable inc
    set pn [cur]
    if {$pn eq "" || [dict get $groups $pn choice] eq ""} return
    set l .capreplace.f.pw.l.t
    set sel [$l selection]
    foreach ref $sel { set inc($ref) [expr {!$inc($ref)}] }
    fill_locs
    $l selection set $sel
    update_sum
}

proc ::capreplace::on_loc_click {x y} {
    variable groups; variable inc
    set l .capreplace.f.pw.l.t
    if {[$l identify column $x $y] ne "#1"} return
    set ref [$l identify item $x $y]
    set pn [cur]
    if {$ref eq "" || $pn eq "" || [dict get $groups $pn choice] eq ""} return
    set inc($ref) [expr {!$inc($ref)}]
    fill_locs
    update_sum
    return -code break
}

proc ::capreplace::jump {} {
    variable refs; variable pageSch
    set ref [.capreplace.f.pw.l.t focus]
    if {$ref eq "" || ![info exists refs($ref)]} return
    set page [lindex [dict get $refs($ref) locs] 0 0]
    if {![info exists pageSch($page)]} return
    if {[catch {OPage $pageSch($page) $page} e]} {
        tk_messageBox -parent .capreplace -icon warning -title "電容換料" -message "無法開啟 $page：$e"
    }
}

proc ::capreplace::do_export {} {
    variable design
    set ext [expr {[info commands ::pinlist::write_xlsx] ne "" ? ".xlsx" : ".csv"}]
    set types [expr {$ext eq ".xlsx" ? {{"Excel" .xlsx} {"CSV" .csv}} : {{"CSV" .csv}}}]
    set p [tk_getSaveFile -parent .capreplace -title "匯出清單" -defaultextension $ext -filetypes $types \
        -initialdir [file dirname $design] -initialfile "[file rootname [file tail $design]]_非X7R電容$ext"]
    if {$p eq ""} return
    if {[catch {export $p} r]} {
        tk_messageBox -parent .capreplace -icon error -title "電容換料" -message $r
    } else {
        tk_messageBox -parent .capreplace -icon info -title "電容換料" -message "已匯出：$r"
    }
    front
}

proc ::capreplace::run {} {
    variable backup
    set p [plan]
    if {![llength $p]} return
    set byNew [dict create]
    foreach x $p { dict lappend byNew "[lindex $x 1] → [lindex $x 2]" [lindex $x 0] }
    set lines {}
    dict for {k v} $byNew { lappend lines "$k：[llength $v] 顆" }
    set msg "要換 [llength $p] 顆電容：\n\n[join [lrange $lines 0 24] \n][expr {[llength $lines] > 25 ? "\n…" : ""}]\n\n"
    if {$backup} {
        if {[is_modified]} { append msg "注意：設計有尚未存檔的修改，備份檔是上次存檔的狀態。\n" }
        append msg "會先備份設計檔。"
    } else { append msg "不備份。" }
    append msg "換完不會存檔。繼續嗎？"
    if {[tk_messageBox -parent .capreplace -icon question -type yesno -title "電容換料" -message $msg] ne "yes"} return
    if {[catch {replace_parts [lmap x $p {list [lindex $x 0] [lindex $x 2]}] $backup} r]} {
        tk_messageBox -parent .capreplace -icon error -title "電容換料" -message "換料失敗：$r"
        return
    }
    set m "已換 [dict get $r done] 顆。"
    if {[dict get $r backup] ne ""} { append m "\n備份：[dict get $r backup]" }
    if {[llength [dict get $r failed]]} { append m "\n\n失敗 [llength [dict get $r failed]] 顆：\n[join [lrange [dict get $r failed] 0 20] \n]" }
    append m "\n\n確認無誤後再存檔。"
    tk_messageBox -parent .capreplace -icon [expr {[llength [dict get $r failed]] ? "warning" : "info"}] -title "電容換料" -message $m
    read_all
}

# ------------------------------------------------------------------ menu

proc ::capreplace::true {args} { return true }
proc ::capreplace::enabled {args} {
    if {[catch {GetActivePMDesign} d] || $d eq "" || $d eq "NULL"} { return false }
    return true
}

proc ::capreplace::install_menu {} {
    catch {UnregisterAction "CapReplaceAction"}
    catch {UnregisterAction "CapReplaceUpdate"}
    RegisterAction "CapReplaceAction" "::capreplace::true" "" "::capreplace::show" ""
    RegisterAction "CapReplaceUpdate" "::capreplace::true" "" "::capreplace::enabled" ""
    catch {
        InsertXMLMenu [list [list "Tools" "CapReplaceMenu"] "" "" [list "action" "&Capacitor Replace (X7R)..." "0" "CapReplaceAction" "CapReplaceUpdate" "" "" "" "Replace non-X7R MLCCs with X7R / X7S parts"] ""]
    }
}

# loaded by the Claude engine (captools.tcl): no menus
if {![info exists ::capturemate_nomenu]} { ::capreplace::install_menu }
