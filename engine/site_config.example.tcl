# site_config.example.tcl -- copy to site_config.tcl and edit.
# site_config.tcl is read by site.tcl when the engine starts (restart Capture
# after a change). It is listed in .gitignore: keep company values out of git.

array set ::orcadai::site::cfg {
    db_table          Parts
    status_field      Part_Status
    status_value      Approved
    symbol_root       {\\your-cis-server\share\SYMBOLS}
    symbol_lib_prefix LIB_
    connector_pn      {^CON}
    cis_encoding      cp950
}

# db_table           CIS table that holds the approved parts
# status_field/value only rows with this status are cached and placed
# symbol_root        folder (or UNC share) with the CIS symbol libraries
# symbol_lib_prefix  library file name = <prefix><first token of Schematic_Part>.OLB
#                    (e.g. LIB_ and 10_R_0 -> LIB_10.OLB)
# connector_pn       regular expression: part numbers that are connectors
#                    (empty: decided from the reference designator only)
# cis_encoding       code page of the CIS Explorer dump (empty: the Windows system code page)
