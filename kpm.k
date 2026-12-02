import cordis_cli from "./vendor/cordis";

import kpm_core from "./src";
import kpm_core.adapters.cli;

fn main() { exit(kpm::main_cli()); }
