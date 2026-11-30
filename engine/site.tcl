# site.tcl -- CaptureMate: settings that depend on your company's CIS database
# and library server. Defaults are neutral; put your own values in
# site_config.tcl next to this file (see site_config.example.tcl). That file is
# ignored by git, so company settings never end up in the repository.

namespace eval ::orcadai::site {
    variable cfg
    array set cfg {
        db_table          Parts
        status_field      Part_Status
        status_value      Approved
        symbol_root       {}
        symbol_lib_prefix {}
        connector_pn      {}
        cis_encoding      {}
    }
    variable dir [file dirname [file normalize [info script]]]
}

if {[file exists [file join $::orcadai::site::dir site_config.tcl]]} {
    source -encoding utf-8 [file join $::orcadai::site::dir site_config.tcl]
}

proc ::orcadai::site::get {key} {
    variable cfg
    if {![info exists cfg($key)]} { return "" }
    return $cfg($key)
}
