# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](http://keepachangelog.com/en/1.0.0/)
and this project adheres to [Semantic Versioning](http://semver.org/spec/v2.0.0.html).

## Unreleased
### Changed
- Replace `ndmreset_ack_i` with per-hart `hart_reset_i` to report hart resets from any cause;
  a hart in reset reads as unavailable and its release sets `havereset` (#234, #236)
  [@phsauter](https://github.com/phsauter)

### Fixed
- Keep `ndmreset_o` low when a `dmcontrol` write clears `dmactive` (#235)
  [@phsauter](https://github.com/phsauter)
- Abstract commands: keep the first `cmderr` unless an exception replaces busy, ignore exception
  stores outside a command, report `cmderr=3` for `regno` above 0x103f, and ignore flag stores
  without the low word's byte enables (#235) [@phsauter](https://github.com/phsauter)
- SBA: autoincrement `sbaddress` on `sbdata0` reads without `sbreadondata` or with a misaligned
  address, gate bus accesses and increments on both error bits, and report an unsupported size
  before misalignment (#235) [@phsauter](https://github.com/phsauter)
- Abstract commands: drain a command that is still running when `dmactive` is cleared, end a command
  whose hart resumes late with `cmderr=4`, and ignore Resuming stores during a reset (#239)
  [@phsauter](https://github.com/phsauter)

## [0.11.0] - 2026-12-15
### Added
- `MaxRegisterAccessWidth` parameter to decouple abstract register width from bus width (#191)
  [@phsauter](https://github.com/phsauter) [@JeanRochCoulon](https://github.com/JeanRochCoulon)
- Verilator regressions for multihart, debug memory, SBA and JTAG DMI (#194, #219, #232)
  [@phsauter](https://github.com/phsauter)

### Changed
- Limit `NrHarts` to 1024 (#218) [@BilalAli10x](https://github.com/BilalAli10x)
- Report DM register conflicts through `cmderr` and `sbbusyerror` instead of DMI busy (#219)
  [@phsauter](https://github.com/phsauter)
- Run `postexec` in a second debug ROM pass, adding 31 to 43 cycles to transfers with `postexec`
  (#225) [@phsauter](https://github.com/phsauter)
- Clarify register access, debug memory protection, WhereTo timing and `hartinfo` in the
  documentation (#215, #226, #228) [@SamuelRiedel](https://github.com/SamuelRiedel)
  [@phsauter](https://github.com/phsauter)

### Fixed
- Multihart: keep halt and resume requests, acknowledgements and status per hart, bind commands to
  the hart selected at admission, and return flags in every byte lane (#194, #204, #219, #230)
  [@phsauter](https://github.com/phsauter) [@devtyagi3909](https://github.com/devtyagi3909)
  [@LuisDonatien](https://github.com/LuisDonatien)
- Abstract commands: ignore commands while `cmderr` is set, validate Access Register options, reject
  transfers to reserved scratch CSRs, preserve registers across program buffer exceptions, and fix
  upper-word data writes on 64-bit buses (#206, #221, #225, #227, #229)
  [@devtyagi3909](https://github.com/devtyagi3909) [@phsauter](https://github.com/phsauter)
- Resets: cancel pending resumes and report `cmderr` for commands cut off by `ndmreset`, and drain
  SBA transfers on DM deactivation (#219, #220, #231) [@phsauter](https://github.com/phsauter)
- SBA: treat `sbaddress1`/`sbdata1` as absent on narrow buses, keep static `sbcs` fields while
  inactive, preserve `sbdata` on bus errors and clear `sberror` bitwise (#216, #217, #223)
  [@BilalAli10x](https://github.com/BilalAli10x) [@phsauter](https://github.com/phsauter)
- DMI: report pending writes and failures at Capture, and ignore IDCODE and DTMCS scans while a
  request is pending (#214, #224) [@lionelZhaowy](https://github.com/lionelZhaowy)
  [@phsauter](https://github.com/phsauter)

## [0.10.1] - 2026-08-07
### Changed
- Replace the obsolete Travis CI infrastructure with public GitHub Actions checks for licenses,
  Slang elaboration, Verible and Verilator linting, and Verilator regressions (#190)
  [@phsauter](https://github.com/phsauter)
- Make the existing test infrastructure Verilator-compatible and remove unused CI and testbench
  remnants (#190) [@phsauter](https://github.com/phsauter)

### Fixed
- Preserve the complete two-bit DMI response and use correctly directed interrupt ID vectors in
  the testbench (#190) [@phsauter](https://github.com/phsauter)
- Guard hart and abstract data register array accesses against invalid indices (#190)
  [@phsauter](https://github.com/phsauter)

## [0.10.0] - 2026-04-01
### Changed
- Replace `fifo_v2` with `fifo_v3` in `dm_csrs` (#185)
  [@phsauter](https://github.com/phsauter)
- Fix the JTAG DMI testbench to pass all required `read_dmi` arguments (#186)
  [@niwis](https://github.com/niwis)

## [0.9.0] - 2025-11-23
### Added
- nextdm register (#160) [@msfchaffner](https://github.com/msfschaffner)
- ack signal for ndmreset [@msfchaffner](https://github.com/msfschaffner)
### Fixed
- hartsel behavior (#160) [@msfchaffner](https://github.com/msfschaffner)
- Wrong reset state after trst_ni (#169)
- dtmcs_q used for declared (#183) [@phsauter](https://github.com/phsauter)

## [0.8.1] - 2023-10-01
### Changed
- debug_rom: Add rst

## [0.8.0] - 2023-04-05
### Fixed
- dm_csrs: Fix W1C behavior of `sberror` (#155) [@andreaskurth](https://github.com/andreaskurth)
- gen_rom.py: Port to python3 (#152) [@andreaskurth](https://github.com/andreaskurth)

### Added
- `xprop_off` to Xprop-incompatible processes (#151) [@andreaskurth](https://github.com/andreaskurth)

## [0.7.0] - 2022-11-02
### Fixed
- 64-bit unaligned accesses (#145) [@creinwar](https://github.com/creinwar)
- Various minor testbench fixes (#146)

### Changed
- Halted, Resume and Exception addresses are now aligned to 8 bytes

## [0.6.0] - 2022-10-11
### Fixed
- Testbench build (#141, #142)
- remote_bitbang tb build for newer GCC versions (#133) [@epsilon537](https://github.com/noytzach)
- 32-bit access to abstract data (#27) [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)
- `dm_mem`: Clear state of hart upon ndmreset (#140) [@andreaskurth](https://github.com/andreaskurth)
- `dmi_jtag_tap`: Bring all state to initial value in test-logic-reset (#139) [@andreaskurth](https://github.com/andreaskurth)
- Fix DMI response when command or SBA are busy (#138) [@andreaskurth](https://github.com/andreaskurth)

### Changed
- Add expontential backoff to read_dmi in tb (#134) [@colluca](https://github.com/colluca)

## [0.5.1] - 2022-04-12
### Fixed
- Fixed dmi_bscane_tap top-level signals

## [0.5.0] - 2022-04-04
### Added
- Add sbaccess8 and sbaccess16 support (#106) [@noytzach](https://github.com/noytzach)
- Implement SBA bad address error (#12) [@msfchaffner](https://github.com/msfschaffner)
- Added random reset tests to dmi testbench.
### Changed
- Implement `dmihardreset` functionaliy in `dtmcs` register.
- `dmi_rst_ni` of `dm_top` is now a synchronous signal. However, `dmi_rst_no` of
  `dmi_jtag` is glitch-free and asserted during all forms (functional or POR) of
  resets.
### Fixed
- Fixed documentation (csr)
- Fixed reset value of sbcs register (#127) [@msfchaffner](https://github.com/msfschaffner)
- Fixed various ascent lint warnings [@msfchaffner](https://github.com/msfschaffner)
- Implement proper CDC flushing behavior on functional resets and JTAG resets (asynchronous or TestLogicReset driven).
- Fix JTAG non-compliance in TestLogicReset state (IR should reset to IDCODE).

## [0.4.1] - 2021-05-04
### Added
### Changed
### Fixed
- Remove superfluous helper variable in dm_csrs.sv
- Synchronized Bender.yml entries
- Various Lint warnings

## [0.4.0] - 2020-11-06
### Added
- Added parameter ReadByteEnable that may be disabled to revert SBA _be_ behavior to 0 on reads
- Optional wrapper `dm_obi_top.sv` that wraps `dm_top` providing an OBI compliant interface
- `tb` that runs dm in conjunction with ri5cy and OpenOCD
- `.travis-ci.yml` running `tb` with verilator

### Changed
- Made second scratch register optional (default is two) from [@zarubaf](https://github.com/zarubaf)
- Use latest version of CV32E40P in testbench (#82) [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)
- Move assertions into separate module (#82) [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)

### Fixed
- Fix for SBA _be_ when reading to match the request size from (#70) [@jm4rtin](https://github.com/jm4rtin)
- Off-by-one error in data and progbuf end address from [@pbing](https://github.com/pbing)
- Haltsum1-3 calculation
- A DMI read of SBAddress0 andSBAddress0 will (wrongly) trigger SBBUSYERROR when
  the system bus master is busy (#93) [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)
- When the two scratch mode is being used, a0 was loaded instead of saved into
  scratch1 (#90) [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)
- dmireset can be accidentally triggered (#89) [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)
- enumeration lint issue in ProgBuf (#84) [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)
- Fix faulty assertion because of bad `hartinfo_i` in testbench (#82)
  [@Silabs-ArjanB](https://github.com/Silabs-ArjanB)
- Return `CmdErrBusy` if accessing data or progbuf while command was executing
  (#79) [@noytzach](https://github.com/noytzach)

## [0.3.0] - 2020-01-23

### Added
- Documentation in `doc/` from [@imphil](https://github.com/imphil)

### Changed
- Various linting issues and cleanups from [@msfschaffner](https://github.com/msfschaffner)

### Fixed
- Corruption on debug exception entry [@tomroberts-lowrisc](https://github.com/tomroberts-lowrisc)
- truncation of `selected_hart`

## [0.2.0] - 2019-08-16

## Added
- Add Bender.yml

### Fixed
- Fix haltsum1, haltsum2 and haltsum3
- Fix minor linter issues

## [0.1.0] - 2019-05-18

### Added
- Parametrize buswidth to support 32-bit and 64-bit cores
- Support arbitrary base addresses in debug ROM
- Add misc helper functions to facilitate code generation
- Add README
- Fork from Ariane

### Changed
- Allow generic number of data registers
- Make JTAG IDCODE parametrizable

### Removed
- Remove ariane specific packages

### Fixed
- Fix resumeack and resumereq behaviour to be cleared and set according to debug
  specification
- Add missing JTAG test logic reset handling
- Fix resume logic in multihart situations
- Fix missing else(s) in system bus access
- Fix bad transitions into program buffer
- Fix error handling when using unsupported abstract commands
- Prevent harts from being in multiple states
- Fix various style issues
