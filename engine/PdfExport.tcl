# PdfExport.tcl -- CaptureMate: export the active design to PDF without dialogs
# (engine 0.7.5).
#
# Uses Capture's own PDF export (capPdfUtil / CapPdfPrint: OrCADPS PostScript
# driver, then Ghostscript), so the PDF has the same net and part bookmarks as
# File > Export > PDF. Ghostscript must be installed (gswin64c.exe or
# gswin32c.exe under C:\Program Files\gs or C:\Program Files (x86)\gs).
#
# Capture's converter step breaks on paths with spaces, so the PDF is written
# to a temporary folder without spaces first and then copied to the target.
#
# Command Window:
#   ::eco::export_pdf                       -> <design folder>/<design>_<YYYYMMDD_HHMM>.pdf
#   ::eco::export_pdf {D:/out/board.pdf}    -> that file (a folder is also accepted)
#   ::eco::export_pdf {} instance 0 1       -> path mode bookmarks overwrite
# Server tool (MCP export_pdf): export_pdf ?path? ?mode? ?bookmarks? ?overwrite?

namespace eval ::orcadai::pdf {}

proc ::orcadai::pdf::find_gs {} {
    set hits {}
    foreach pat {
        {C:/Program Files/gs/*/bin/gswin64c.exe}
        {C:/Program Files (x86)/gs/*/bin/gswin64c.exe}
        {C:/Program Files/gs/*/bin/gswin32c.exe}
        {C:/Program Files (x86)/gs/*/bin/gswin32c.exe}
    } {
        set l [lsort -dictionary [glob -nocomplain $pat]]
        if {[llength $l]} { return [lindex $l end] }
    }
    foreach exe {gswin64c.exe gswin32c.exe} {
        set p [auto_execok $exe]
        if {$p ne ""} { return [file normalize [lindex $p 0]] }
    }
    error "Ghostscript not found: install it from https://ghostscript.com/releases/gsdnld.html (gswin64c.exe or gswin32c.exe)"
}

proc ::orcadai::pdf::tmp_dir {} {
    foreach d [list [file join $::orcadai::srv::dir pdf_tmp] \
                   [file join [expr {[info exists ::env(TEMP)] ? $::env(TEMP) : "C:/Windows/Temp"}] capturemate_pdf] \
                   {C:/capturemate_pdf}] {
        set d [file normalize $d]
        if {[string first " " $d] >= 0} continue
        if {[catch {file mkdir $d}]} continue
        if {[file writable $d]} { return $d }
    }
    error "no writable temporary folder without spaces for the PDF converter"
}

# target path from the user's argument
proc ::orcadai::pdf::target {out dsn} {
    set base [file rootname [file tail $dsn]]
    set name "${base}_[clock format [clock seconds] -format %Y%m%d_%H%M].pdf"
    if {$out eq ""} { return [file join [file dirname $dsn] $name] }
    set out [string map {\\ /} $out]
    if {[file pathtype $out] ne "absolute"} { set out [file join [file dirname $dsn] $out] }
    if {[file isdirectory $out]} { return [file join $out $name] }
    if {[string tolower [file extension $out]] ne ".pdf"} { append out .pdf }
    return [file normalize $out]
}

proc ::orcadai::pdf::count_pages {file} {
    if {[catch {
        set f [open $file rb]; set data [read $f]; close $f
    }]} { return "" }
    set n [regexp -all -- {/Type\s*/Page[^s]} $data]
    if {$n > 0} { return $n }
    # page objects compressed in object streams: take the largest /Count
    set best 0
    foreach {- c} [regexp -all -inline -- {/Count\s+(\d+)} $data] { if {$c > $best} { set best $c } }
    return [expr {$best > 0 ? $best : ""}]
}

proc ::orcadai::pdf_export {{out ""} {mode occurrence} {bookmarks 1} {force 0}} {
    package require capPdfUtil
    set dsn [::orcadai::srv::active_design_path]
    # 0.7.26: Capture prints the design of the active Project Manager. When a page of
    # another design is the active window, the PDF would carry the wrong design (seen
    # 2026-11-30: a file named after one design held another). Refuse then.
    set pgd ""
    catch { set p [GetActivePage]; if {$p ne "" && $p ne "NULL"} { set pgd [::orcadai::design_path $p] } }
    if {$pgd ne "" && ![string equal -nocase [file normalize $pgd] [file normalize $dsn]]} {
        error "WRONG DESIGN: the active page belongs to $pgd, but the active Project Manager is $dsn, and Capture prints the design of the Project Manager. Click the tab of [file tail $pgd] at the bottom of the Project Manager (or close the other project), then export again. Nothing was printed."
    }
    set mode [string tolower $mode]
    if {$mode ni {occurrence occ instance inst}} { error "mode must be occurrence or instance" }
    set inst [expr {$mode in {instance inst} ? 1 : 0}]
    set bm [expr {[string is true -strict $bookmarks] ? 1 : 0}]
    set force [string is true -strict $force]

    set target [pdf::target $out $dsn]
    if {[file exists $target] && !$force} { error "$target already exists (overwrite=true to replace it)" }
    if {![file isdirectory [file dirname $target]]} { error "folder does not exist: [file dirname $target]" }
    if {[file exists $target] && ![file writable $target]} { error "$target is not writable (open in a PDF viewer?)" }

    set gs [pdf::find_gs]
    set idx [expr {[string match -nocase *gswin64c* $gs] ? 2 : 1}]
    set drv "OrCADPS_[COrTclUtils_sGetReleaseVersion]"
    if {[capIsPrinterDriverAvailable $drv] == 0} { error "PostScript printer driver $drv is not installed (Capture installation)" }

    set tmp [pdf::tmp_dir]
    set tname [regsub -all {[^A-Za-z0-9_.-]} [file rootname [file tail $target]] _].pdf
    set tpdf [file join $tmp $tname]
    catch {file delete -force $tpdf}
    set tlog "${tmp}result.txt"

    # dialog options: set ours, put the previous ones back afterwards
    set keys {capPDFDriver capPDFPrintingMode capPDFOrientation capPDFCreatePropertiesFile
              capPDFCreateNetAndBookmark capPDFPaperSize}
    set old {}
    foreach k $keys { dict set old $k [GetOptionString $k] }
    set cmd "{$gs} -sDEVICE=pdfwrite -sOutputFile=\$::capPdfUtil::mPdfFilePath -dBATCH -dNOPAUSE \$::capPdfUtil::mPSFilePath"
    # the converter is kept, so File > Export > PDF finds Ghostscript too
    SetOptionString capPDFCommandIndex $idx
    SetOptionString capPDFCommand$idx $cmd
    SetOptionString capPDFConverter [lindex [lindex $::capPdfUtil::mPSToPDFConverterList $idx] 0]
    SetOptionString capPDFDriver $drv
    SetOptionString capPDFPrintingMode $inst
    SetOptionString capPDFOrientation 1
    SetOptionString capPDFCreatePropertiesFile 0
    SetOptionString capPDFCreateNetAndBookmark $bm
    SetOptionString capPDFPaperSize 0

    # 0.7.26: Capture prints what is selected in the Project Manager; with nothing
    # selected it prints nothing ("no PDF written"). Select the schematic folder of
    # the active page (SelectPMItem finds folders by name, not the .dsn item).
    # Works when this design's Project Manager is the active one.
    set selnote ""
    if {[catch {
        set sch [::orcadai::cstr [[GetActivePage] GetOwner] GetName]
        SelectPMItem $sch
        if {[GetSelectedPMItems] eq ""} { error "nothing selected" }
    } e]} {
        set selnote " The schematic folder could not be selected automatically ($e): click this design's tab at the bottom of the Project Manager, then click its .dsn, and export again."
    }
    set t0 [clock seconds]
    set rc [catch {::capPdfUtil::printPdfEx $tmp $tname 1 0} err]
    dict for {k v} $old { SetOptionString $k $v }
    set secs [expr {[clock seconds] - $t0}]

    if {$rc} { error "PDF export failed: $err" }
    if {![file exists $tpdf] || [file size $tpdf] == 0 || [file mtime $tpdf] < $t0 - 1} {
        set why ""
        catch { set f [open $tlog r]; set why [string trim [read $f]]; close $f }
        error "PDF export failed: no PDF written[expr {$why ne "" ? "; converter said: [string range $why 0 600]" : ""}] (Capture session log has details).$selnote"
    }
    set pages [pdf::count_pages $tpdf]
    file copy -force $tpdf $target
    catch {file delete -force $tpdf}
    catch {file delete -force $tlog}

    set mb [format %.2f [expr {[file size $target] / 1048576.0}]]
    return "PDF written: $target\n$mb MB[expr {$pages ne "" ? ", $pages pages" : ""}], [expr {$inst ? "instance" : "occurrence"}] mode, net/part bookmarks [expr {$bm ? "on" : "off"}], ${secs} s\ndesign: $dsn\nconverter: $gs"
}

proc ::orcadai::srv::t_export_pdf {{out ""} {mode occurrence} {bookmarks 1} {force 0}} {
    return [::orcadai::pdf_export $out $mode $bookmarks $force]
}
namespace eval ::orcadai::srv { dict set tools export_pdf {0 4} }

namespace eval ::eco {}
proc ::eco::export_pdf {args} { return [::orcadai::pdf_export {*}$args] }
