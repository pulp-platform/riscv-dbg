/* Copyright 2018 ETH Zurich and University of Bologna.
 * Copyright and related rights are licensed under the Solderpad Hardware
 * License, Version 0.51 (the “License”); you may not use this file except in
 * compliance with the License.  You may obtain a copy of the License at
 * http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
 * or agreed to in writing, software, hardware and materials distributed under
 * this License is distributed on an “AS IS” BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied. See the License for the
 * specific language governing permissions and limitations under the License.
 *
 * File:  dm_csrs.sv
 * Author: Florian Zaruba <zarubaf@iis.ee.ethz.ch>
 * Date:   30.6.2018
 *
 * Description: Debug CSRs. Communication over Debug Transport Module (DTM)
 */

module dm_csrs #(
  parameter int unsigned        NrHarts          = 1,
  parameter int unsigned        BusWidth         = 32,
  parameter logic [NrHarts-1:0] SelectableHarts  = {NrHarts{1'b1}},
  // Advertise support for the halt-on-reset sequence in
  // dmstatus.hasresethaltreq. Leave this at 0 unless the harts actually
  // honour the request: when hasresethaltreq is set, the Debug
  // Specification requires a hart with its halt-on-reset request bit set
  // to enter Debug Mode out of reset, so advertising it on a system that
  // cannot perform the sequence would be non-compliant.
  parameter bit                 HasResetHaltReq  = 1'b0
) (
  input  logic                              clk_i,           // Clock
  input  logic                              rst_ni,          // Asynchronous reset active low
  input  logic [31:0]                       next_dm_addr_i,  // Static next_dm word address.
  input  logic                              testmode_i,
  input  logic                              dmi_rst_ni,      // sync. DTM reset,
                                                             // active-low
  input  logic                              dmi_req_valid_i,
  output logic                              dmi_req_ready_o,
  input  dm::dmi_req_t                      dmi_req_i,
  // every request needs a response one cycle later
  output logic                              dmi_resp_valid_o,
  input  logic                              dmi_resp_ready_i,
  output dm::dmi_resp_t                     dmi_resp_o,
  // global ctrl
  output logic                              ndmreset_o,      // non-debug module reset active-high
  input  logic [NrHarts-1:0]                hart_reset_i,    // hart is in reset (clk_i)
  output logic                              dmactive_o,      // 1 -> debug-module is active,
                                                             // 0 -> synchronous re-set
  // hart status
  input  dm::hartinfo_t [NrHarts-1:0]       hartinfo_i,      // static hartinfo
  input  logic [NrHarts-1:0]                halted_i,        // hart is halted
  input  logic [NrHarts-1:0]                unavailable_i,   // e.g.: powered down
  input  logic [NrHarts-1:0]                resumeack_i,     // hart acknowledged resume request
  // hart control
  output logic [19:0]                       hartsel_o,       // hartselect to ctrl module
  output logic [NrHarts-1:0]                haltreq_o,       // request to halt a hart
  output logic [NrHarts-1:0]                resumereq_o,     // request hart to resume
  // Clears stale acknowledgements before issuing new resume requests
  output logic [NrHarts-1:0]                clear_resumeack_o,
  output logic [NrHarts-1:0]                resethaltreq_o,    // halt-on-reset request per hart

  output logic                              cmd_valid_o,       // debugger writing to cmd field
  output dm::command_t                      cmd_o,             // abstract command
  input  logic                              cmderror_valid_i,  // an error occurred
  input  dm::cmderr_e                       cmderror_i,        // this error occurred
  input  logic                              cmdbusy_i,         // cmd is currently busy executing

  output logic [dm::ProgBufSize-1:0][31:0]  progbuf_o, // to system bus
  output logic [dm::DataCount-1:0][31:0]    data_o,

  input  logic [dm::DataCount-1:0][31:0]    data_i,
  input  logic                              data_valid_i,
  // system bus access module (SBA)
  output logic [BusWidth-1:0]               sbaddress_o,
  input  logic [BusWidth-1:0]               sbaddress_i,
  output logic                              sbaddress_write_valid_o,
  // control signals in
  output logic                              sbreadonaddr_o,
  output logic                              sbautoincrement_o,
  output logic [2:0]                        sbaccess_o,
  // data out
  output logic                              sbreadondata_o,
  output logic [BusWidth-1:0]               sbdata_o,
  output logic                              sbdata_read_valid_o,
  output logic                              sbdata_write_valid_o,
  // read data in
  input  logic [BusWidth-1:0]               sbdata_i,
  input  logic                              sbdata_valid_i,
  // control signals
  input  logic                              sbbusy_i,
  input  logic                              sberror_valid_i, // bus error occurred
  input  logic [2:0]                        sberror_i // bus error occurred
);
  // the amount of bits we need to represent all harts
  localparam int unsigned DataIndexWidth = $clog2(dm::DataCount);
  localparam int unsigned HartSelLen = (NrHarts == 1) ? 1 : $clog2(NrHarts);
  localparam int unsigned NrHartsAligned = 2**HartSelLen;
  // Keep only the implemented WARL hart-select bits
  localparam logic [19:0] HartSelMask = 20'((2**$clog2(NrHarts)) - 1);

  dm::dtm_op_e dtm_op;
  assign dtm_op = dm::dtm_op_e'(dmi_req_i.op);

  logic        resp_queue_full;
  logic        resp_queue_empty;
  logic        resp_queue_push;
  logic        resp_queue_pop;

  localparam dm::dm_csr_e DataEnd = dm::dm_csr_e'(dm::Data0 + {4'h0, dm::DataCount} - 8'h1);
  localparam dm::dm_csr_e ProgBufEnd = dm::dm_csr_e'(dm::ProgBuf0 + {4'h0, dm::ProgBufSize} - 8'h1);

  logic [31:0] haltsum0, haltsum1, haltsum2, haltsum3;
  logic [((NrHarts-1)/2**5 + 1) * 32 - 1 : 0] halted;
  logic [(NrHarts-1)/2**5:0][31:0] halted_reshaped0;
  logic [(NrHarts-1)/2**10:0][31:0] halted_reshaped1;
  logic [(NrHarts-1)/2**15:0][31:0] halted_reshaped2;
  logic [((NrHarts-1)/2**10+1)*32-1:0] halted_flat1;
  logic [((NrHarts-1)/2**15+1)*32-1:0] halted_flat2;
  logic [31:0] halted_flat3;

  // haltsum0
  logic [14:0] hartsel_idx0;
  always_comb begin : p_haltsum0
    halted              = '0;
    haltsum0            = '0;
    hartsel_idx0        = hartsel_o[19:5];
    halted[NrHarts-1:0] = halted_i & ~(unavailable_i | hart_reset_i) & SelectableHarts;
    halted_reshaped0    = halted;
    if (hartsel_idx0 < 15'((NrHarts-1)/2**5+1)) begin
      haltsum0 = halted_reshaped0[hartsel_idx0];
    end
  end

  // haltsum1
  logic [9:0] hartsel_idx1;
  always_comb begin : p_reduction1
    halted_flat1 = '0;
    haltsum1     = '0;
    hartsel_idx1 = hartsel_o[19:10];

    for (int unsigned k = 0; k < (NrHarts-1)/2**5+1; k++) begin
      halted_flat1[k] = |halted_reshaped0[k];
    end
    halted_reshaped1 = halted_flat1;

    if (hartsel_idx1 < 10'(((NrHarts-1)/2**10+1))) begin
      haltsum1 = halted_reshaped1[hartsel_idx1];
    end
  end

  // haltsum2
  logic [4:0] hartsel_idx2;
  always_comb begin : p_reduction2
    halted_flat2 = '0;
    haltsum2     = '0;
    hartsel_idx2 = hartsel_o[19:15];

    for (int unsigned k = 0; k < (NrHarts-1)/2**10+1; k++) begin
      halted_flat2[k] = |halted_reshaped1[k];
    end
    halted_reshaped2 = halted_flat2;

    if (hartsel_idx2 < 5'(((NrHarts-1)/2**15+1))) begin
      haltsum2         = halted_reshaped2[hartsel_idx2];
    end
  end

  // haltsum3
  always_comb begin : p_reduction3
    halted_flat3 = '0;
    for (int unsigned k = 0; k < NrHarts/2**15+1; k++) begin
      halted_flat3[k] = |halted_reshaped2[k];
    end
    haltsum3 = halted_flat3;
  end


  dm::dmstatus_t      dmstatus;
  dm::dmcontrol_t     dmcontrol_d, dmcontrol_q;
  dm::abstractcs_t    abstractcs;
  dm::cmderr_e        cmderr_d, cmderr_q;
  dm::command_t       command_d, command_q;
  logic               cmd_valid_d, cmd_valid_q;
  logic               cmdbusy;
  dm::abstractauto_t  abstractauto_d, abstractauto_q;
  dm::sbcs_t          sbcs_d, sbcs_q;
  dm::sbcs_t          sbcs_rdata;
  logic               sbreset, sbdrain_d, sbdrain_q;
  logic               sbclear;
  logic [63:0]        sbaddr_d, sbaddr_q;
  logic [63:0]        sbdata_d, sbdata_q;

  logic [NrHarts-1:0] havereset_d, havereset_q, hart_reset_q;
  logic [NrHarts-1:0] haltreq_d, haltreq_q;
  logic [NrHarts-1:0] resume_pending_d, resume_pending_q;
  logic [NrHarts-1:0] resethaltreq_d, resethaltreq_q;
  logic [HartSelLen-1:0] resethaltsel;
  // program buffer
  logic [dm::ProgBufSize-1:0][31:0] progbuf_d, progbuf_q;
  logic [dm::DataCount-1:0][31:0] data_d, data_d_dmi, data_q;

  logic [HartSelLen-1:0] selected_hart;
  logic                  selected_hart_valid;

  dm::dmi_resp_t resp_queue_inp;

  assign dmi_resp_valid_o     = ~resp_queue_empty;
  assign dmi_req_ready_o      = ~resp_queue_full;
  assign resp_queue_push      = dmi_req_valid_i & dmi_req_ready_o;
  // SBA
  // A pending sberror or sbbusyerror blocks new bus accesses
  assign sbclear = sbcs_q.sberror == '0 && !sbcs_q.sbbusyerror;
  assign sbautoincrement_o = sbcs_q.sbautoincrement;
  assign sbreadonaddr_o    = sbcs_q.sbreadonaddr;
  assign sbreadondata_o    = sbcs_q.sbreadondata;
  assign sbaccess_o        = sbcs_q.sbaccess;
  assign sbdata_o          = sbdata_q[BusWidth-1:0];
  assign sbaddress_o       = sbaddr_q[BusWidth-1:0];

  assign hartsel_o           = {dmcontrol_q.hartselhi, dmcontrol_q.hartsello};
  assign selected_hart       = hartsel_o[HartSelLen-1:0];
  assign selected_hart_valid = selected_hart <= HartSelLen'(NrHarts - 1);

  logic [NrHartsAligned-1:0] havereset_q_aligned, resumeack_aligned, unavailable_aligned,
                             halted_aligned;
  assign resumeack_aligned   = NrHartsAligned'(resumeack_i);
  // A hart in reset reads as unavailable, so debuggers wait for its release
  assign unavailable_aligned = NrHartsAligned'(unavailable_i | hart_reset_i) |
                               ~NrHartsAligned'(SelectableHarts);
  assign halted_aligned      = NrHartsAligned'(halted_i);

  assign havereset_q_aligned = NrHartsAligned'(havereset_q);

  dm::hartinfo_t [NrHartsAligned-1:0] hartinfo_aligned;
  always_comb begin : p_hartinfo_align
    hartinfo_aligned = '0;
    hartinfo_aligned[NrHarts-1:0] = hartinfo_i;
  end

  // helper variables
  dm::dm_csr_e dm_csr_addr;
  dm::sbcs_t sbcs;
  logic [3:0] autoexecdata_idx; // 0 == Data0 ... 11 == Data11

  // Decode immediate write effects independently of stored CSR state
  logic [19:0]           dmcontrol_write_hartsel;
  logic [HartSelLen-1:0] dmcontrol_write_hart;
  logic                  dmcontrol_write_hart_valid;
  logic                  dmcontrol_write_accepted;
  logic                  dmcontrol_write_resumereq;
  logic                  dmcontrol_write_haltreq;
  logic                  dmcontrol_write_dmactive;

  // Get the data index, i.e. 0 for dm::Data0 up to 11 for dm::Data11
  assign dm_csr_addr = dm::dm_csr_e'({1'b0, dmi_req_i.addr});
  // Xilinx Vivado 2020.1 does not allow subtraction of two enums; do the subtraction with logic
  // types instead.
  assign autoexecdata_idx = 4'({dm_csr_addr} - {dm::Data0});

  assign cmdbusy = cmd_valid_q || cmdbusy_i;

  assign dmcontrol_write_hartsel = {dmi_req_i.data[15:6], dmi_req_i.data[25:16]}
                                   & HartSelMask;
  assign dmcontrol_write_hart = dmcontrol_write_hartsel[HartSelLen-1:0];
  assign dmcontrol_write_hart_valid = dmcontrol_write_hartsel <= 20'(NrHarts - 1);
  assign dmcontrol_write_accepted = dmi_req_ready_o && dmi_req_valid_i &&
                                    dtm_op == dm::DTM_WRITE &&
                                    dm_csr_addr == dm::DMControl;
  assign dmcontrol_write_resumereq = dmcontrol_write_accepted && !cmdbusy && dmi_req_i.data[30];
  assign dmcontrol_write_haltreq = dmi_req_i.data[31];
  assign dmcontrol_write_dmactive = dmi_req_i.data[0];

  always_comb begin : p_clear_resumeack
    clear_resumeack_o = '0;
    if (dmcontrol_write_resumereq && !dmcontrol_write_haltreq &&
        dmcontrol_write_hart_valid && SelectableHarts[dmcontrol_write_hart]) begin
      clear_resumeack_o[dmcontrol_write_hart] = 1'b1;
    end
  end

  always_comb (*xprop_off *) begin : csr_read_write
    // --------------------
    // Static Values (R/O)
    // --------------------
    // dmstatus
    dmstatus    = '0;
    dmstatus.version = dm::DbgVersion013;
    // no authentication implemented
    dmstatus.authenticated = 1'b1;
    // halt-on-reset support is advertised only when the integrator has
    // confirmed the harts honour the request
    dmstatus.hasresethaltreq = HasResetHaltReq;
    // TODO(zarubaf) things need to change here if we implement the array mask
    dmstatus.allhavereset = havereset_q_aligned[selected_hart];
    dmstatus.anyhavereset = havereset_q_aligned[selected_hart];

    dmstatus.allresumeack = resumeack_aligned[selected_hart];
    dmstatus.anyresumeack = resumeack_aligned[selected_hart];

    if (!selected_hart_valid) begin
      dmstatus.allnonexistent = 1'b1;
      dmstatus.anynonexistent = 1'b1;
    end else if (unavailable_aligned[selected_hart]) begin
      dmstatus.allunavail = 1'b1;
      dmstatus.anyunavail = 1'b1;
    end else if (halted_aligned[selected_hart]) begin
      dmstatus.allhalted = 1'b1;
      dmstatus.anyhalted = 1'b1;
    end else begin
      dmstatus.allrunning = 1'b1;
      dmstatus.anyrunning = 1'b1;
    end

    // abstractcs
    abstractcs = '0;
    abstractcs.datacount = dm::DataCount;
    abstractcs.progbufsize = dm::ProgBufSize;
    abstractcs.busy = cmdbusy;
    abstractcs.cmderr = cmderr_q;

    // abstractautoexec
    abstractauto_d = abstractauto_q;
    abstractauto_d.zero0 = '0;

    // default assignments
    havereset_d         = havereset_q;
    dmcontrol_d         = dmcontrol_q;
    haltreq_d           = haltreq_q;
    resume_pending_d     = resume_pending_q;
    // Acknowledgements retire only the corresponding pending actions
    resume_pending_d    &= ~resumeack_i;
    resethaltreq_d      = resethaltreq_q;
    cmderr_d            = cmderr_q;
    command_d           = command_q;
    progbuf_d           = progbuf_q;
    data_d_dmi          = data_q;
    sbcs_d              = sbcs_q;
    sbaddr_d            = 64'(sbaddress_i);
    sbdata_d            = sbdata_q;

    resp_queue_inp.data     = 32'h0;
    // Register conflicts complete on DMI and set cmderr or sbbusyerror.
    resp_queue_inp.resp     = dm::DTM_SUCCESS;
    cmd_valid_d             = 1'b0;
    sbaddress_write_valid_o = 1'b0;
    sbdata_read_valid_o     = 1'b0;
    sbdata_write_valid_o    = 1'b0;

    // helper variables
    sbcs = '0;
    resethaltsel = '0;

    // reads
    if (dmi_req_ready_o && dmi_req_valid_i && dtm_op == dm::DTM_READ) begin
      unique case (dm_csr_addr) inside
        [(dm::Data0):DataEnd]: begin
          resp_queue_inp.data = data_q[DataIndexWidth'(autoexecdata_idx)];
          if (!cmdbusy) begin
            // check whether we need to re-execute the command (just give a cmd_valid)
            if (cmderr_q == dm::CmdErrNone)
              cmd_valid_d = abstractauto_q.autoexecdata[autoexecdata_idx];
          // An abstract command was executing while one of the data registers was read
          end else begin
            if (cmderr_q == dm::CmdErrNone) begin
              cmderr_d = dm::CmdErrBusy;
            end
          end
        end
        dm::DMControl:    resp_queue_inp.data = dmcontrol_q;
        dm::DMStatus:     resp_queue_inp.data = dmstatus;
        dm::Hartinfo:     resp_queue_inp.data = hartinfo_aligned[selected_hart];
        dm::AbstractCS:   resp_queue_inp.data = abstractcs;
        dm::AbstractAuto: resp_queue_inp.data = abstractauto_q;
        dm::Command:      resp_queue_inp.data = '0;
        dm::NextDM:       resp_queue_inp.data = next_dm_addr_i;
        [(dm::ProgBuf0):ProgBufEnd]: begin
          resp_queue_inp.data = progbuf_q[dmi_req_i.addr[$clog2(dm::ProgBufSize)-1:0]];
          if (!cmdbusy) begin
            // check whether we need to re-execute the command (just give a cmd_valid)
            // range of autoexecprogbuf is 31:16
            if (cmderr_q == dm::CmdErrNone)
              cmd_valid_d = abstractauto_q.autoexecprogbuf[{1'b1, dmi_req_i.addr[3:0]}];

          // An abstract command was executing while one of the progbuf registers was read
          end else begin
            if (cmderr_q == dm::CmdErrNone) begin
              cmderr_d = dm::CmdErrBusy;
            end
          end
        end
        dm::HaltSum0: resp_queue_inp.data = haltsum0;
        dm::HaltSum1: resp_queue_inp.data = haltsum1;
        dm::HaltSum2: resp_queue_inp.data = haltsum2;
        dm::HaltSum3: resp_queue_inp.data = haltsum3;
        dm::SBCS: begin
          resp_queue_inp.data = sbcs_rdata;
        end
        dm::SBAddress0: begin
          resp_queue_inp.data = sbdrain_q ? 32'b0 : sbaddr_q[31:0];
        end
        dm::SBAddress1: begin
          // sbaddress1 is present only if sbasize > 32
          if (BusWidth > 32) begin
            resp_queue_inp.data = sbdrain_q ? 32'b0 : sbaddr_q[63:32];
          end
        end
        dm::SBData0: begin
          // access while the SBA was busy
          if (sbbusy_i) begin
            sbcs_d.sbbusyerror = 1'b1;
          end else begin
            sbdata_read_valid_o = sbclear;
            resp_queue_inp.data = sbdata_q[31:0];
            // The read increments sbaddress even without a bus read (Debug 0.13.2 §3.12.23)
            if (sbclear && sbcs_q.sbautoincrement && !sbcs_q.sbreadondata) begin
              sbaddr_d = sbaddr_q + (64'd1 << sbcs_q.sbaccess);
            end
          end
        end
        dm::SBData1: begin
          // sbdata1 is present only if sbaccess64 or sbaccess128 is set
          if (BusWidth >= 64) begin
            // access while the SBA was busy
            if (sbbusy_i) begin
              sbcs_d.sbbusyerror = 1'b1;
            end else begin
              resp_queue_inp.data = sbdata_q[63:32];
            end
          end
        end
        default:;
      endcase
    end

    // write
    if (dmi_req_ready_o && dmi_req_valid_i && dtm_op == dm::DTM_WRITE) begin
      unique case (dm_csr_addr) inside
        [(dm::Data0):DataEnd]: begin
          if (dm::DataCount > 0) begin
            // attempts to write them while busy is set does not change their value
            if (!cmdbusy) begin
              data_d_dmi[dmi_req_i.addr[DataIndexWidth-1:0]] = dmi_req_i.data;
              // check whether we need to re-execute the command (just give a cmd_valid)
              if (cmderr_q == dm::CmdErrNone)
                cmd_valid_d = abstractauto_q.autoexecdata[autoexecdata_idx];
            //An abstract command was executing while one of the data registers was written
            end else begin
              if (cmderr_q == dm::CmdErrNone) begin
                cmderr_d = dm::CmdErrBusy;
              end
            end
          end
        end
        dm::DMControl: begin
          if (cmdbusy) begin
            dmcontrol_d.ndmreset = dmi_req_i.data[1];
            dmcontrol_d.dmactive = dmi_req_i.data[0];
          end else begin
            dmcontrol_d = dmi_req_i.data;
          end
          // Clearing dmactive resets all other fields, so ndmreset must not pulse
          if (!dmi_req_i.data[0]) dmcontrol_d = '0;
          if (!cmdbusy && dmcontrol_q.dmactive && dmcontrol_write_dmactive &&
              dmcontrol_write_hart_valid && SelectableHarts[dmcontrol_write_hart]) begin
            haltreq_d[dmcontrol_write_hart] = dmcontrol_write_haltreq;
            if (dmcontrol_d.ackhavereset) begin
              havereset_d[dmcontrol_write_hart] = 1'b0;
            end
          end
          // halt-on-reset: set/clear applies to the hart selected by THIS write
          resethaltsel = HartSelLen'({dmcontrol_d.hartselhi, dmcontrol_d.hartsello});
          if (resethaltsel <= HartSelLen'(NrHarts-1)) begin
            // setresethaltreq writes the bit "unless clrresethaltreq is
            // simultaneously set to 1", so clear wins on a conflicting write
            if (dmcontrol_d.clrresethaltreq) begin
              resethaltreq_d[resethaltsel] = 1'b0;
            end else if (dmcontrol_d.setresethaltreq) begin
              resethaltreq_d[resethaltsel] = 1'b1;
            end
          end
        end
        dm::DMStatus:; // write are ignored to R/O register
        dm::Hartinfo:; // hartinfo is R/O
        // only command error is write-able
        dm::AbstractCS: begin // W1C
          // Gets set if an abstract command fails. The bits in this
          // field remain set until they are cleared by writing 1 to
          // them. No abstract command is started until the value is
          // reset to 0.
          // reads during abstract command execution are not allowed
          if (!cmdbusy) begin
            cmderr_d = dm::cmderr_e'(~dmi_req_i.data[10:8] & cmderr_q);
          end else begin
            if (cmderr_q == dm::CmdErrNone) begin
              cmderr_d = dm::CmdErrBusy;
            end
          end
        end
        dm::Command: begin
          // writes are ignored if a command is already busy or if cmderr is non-zero
          if (!cmdbusy && cmderr_q == dm::CmdErrNone) begin
            cmd_valid_d = 1'b1;
            command_d = dm::command_t'(dmi_req_i.data);
          // if there was an attempted to write during a busy execution
          // and the cmderror field is zero set the busy error
          end else if (cmdbusy) begin
            if (cmderr_q == dm::CmdErrNone) begin
              cmderr_d = dm::CmdErrBusy;
            end
          end
        end
        dm::NextDM:; // nextdm is R/O
        dm::AbstractAuto: begin
          // this field can only be written legally when there is no command executing
          if (!cmdbusy) begin
            abstractauto_d                 = 32'h0;
            abstractauto_d.autoexecdata    = 12'(dmi_req_i.data[dm::DataCount-1:0]);
            abstractauto_d.autoexecprogbuf = 16'(dmi_req_i.data[dm::ProgBufSize-1+16:16]);
          end else begin
            if (cmderr_q == dm::CmdErrNone) begin
              cmderr_d = dm::CmdErrBusy;
            end
          end
        end
        [(dm::ProgBuf0):ProgBufEnd]: begin
          // attempts to write them while busy is set does not change their value
          if (!cmdbusy) begin
            progbuf_d[dmi_req_i.addr[$clog2(dm::ProgBufSize)-1:0]] = dmi_req_i.data;
            // check whether we need to re-execute the command (just give a cmd_valid)
            // this should probably throw an error if executed during another command
            // was busy
            // range of autoexecprogbuf is 31:16
            if (cmderr_q == dm::CmdErrNone)
              cmd_valid_d = abstractauto_q.autoexecprogbuf[{1'b1, dmi_req_i.addr[3:0]}];
          //An abstract command was executing while one of the progbuf registers was written
          end else begin
            if (cmderr_q == dm::CmdErrNone) begin
              cmderr_d = dm::CmdErrBusy;
            end
          end
        end
        dm::SBCS: begin
          // access while the SBA was busy
          if (sbbusy_i) begin
            sbcs_d.sbbusyerror = 1'b1;
          end else begin
            sbcs = dm::sbcs_t'(dmi_req_i.data);
            sbcs_d = sbcs;
            // R/W1C
            sbcs_d.sbbusyerror = sbcs_q.sbbusyerror & (~sbcs.sbbusyerror);
            sbcs_d.sberror     = sbcs_q.sberror & ~sbcs.sberror;
          end
        end
        dm::SBAddress0: begin
          // access while the SBA was busy
          if (sbbusy_i) begin
            sbcs_d.sbbusyerror = 1'b1;
          end else begin
            sbaddr_d[31:0] = dmi_req_i.data;
            sbaddress_write_valid_o = sbclear;
          end
        end
        dm::SBAddress1: begin
          // sbaddress1 is present only if sbasize > 32
          if (BusWidth > 32) begin
            // access while the SBA was busy
            if (sbbusy_i) begin
              sbcs_d.sbbusyerror = 1'b1;
            end else begin
              sbaddr_d[63:32] = dmi_req_i.data;
            end
          end
        end
        dm::SBData0: begin
          // access while the SBA was busy
          if (sbbusy_i) begin
            sbcs_d.sbbusyerror = 1'b1;
          // With an error pending, sbdata0 accesses do nothing (Debug 0.13.2 §3.12.23)
          end else if (sbclear) begin
            sbdata_d[31:0] = dmi_req_i.data;
            sbdata_write_valid_o = 1'b1;
          end
        end
        dm::SBData1: begin
          // sbdata1 is present only if sbaccess64 or sbaccess128 is set
          if (BusWidth >= 64) begin
            // access while the SBA was busy
            if (sbbusy_i) begin
              sbcs_d.sbbusyerror = 1'b1;
            end else begin
              sbdata_d[63:32] = dmi_req_i.data;
            end
          end
        end
        default:;
      endcase
    end
    // An exception keeps the sticky busy bit, so it may replace busy (Debug 0.13.2 §3.12.6)
    if (cmderror_valid_i && (cmderr_q == dm::CmdErrNone ||
        (cmderr_q == dm::CmdErrBusy && cmderror_i == dm::CmdErrorException))) begin
      cmderr_d = cmderror_i;
    end

    // Set on release so that debuggers waiting for havereset find the hart out of reset;
    // the release outranks a same-cycle ackhavereset
    havereset_d |= hart_reset_q & ~hart_reset_i;
    // -------------
    // System Bus
    // -------------
    // Hold the bus payload through grant and discard the response from the previous session.
    sbreset = !dmcontrol_q.dmactive || !dmcontrol_d.dmactive;
    sbdrain_d = (sbreset || sbdrain_q) && sbbusy_i &&
                !sbdata_valid_i && !sberror_valid_i;
    if (sbreset) sbcs_d = '0;
    if (sbreset || sbdrain_q) begin
      sbcs_d.sbaccess = sbdrain_d ? sbcs_q.sbaccess : 3'd2;
      sbaddr_d = sbdrain_d ? sbaddr_q : '0;
      sbdata_d = sbdrain_d ? sbdata_q : '0;
    end else begin
      if (sberror_valid_i) sbcs_d.sberror = sberror_i;
      if (sbdata_valid_i) sbdata_d = 64'(sbdata_i);
    end

    // dmcontrol
    // TODO(zarubaf) we currently do not implement the hartarry mask
    dmcontrol_d.hasel           = 1'b0;
    // we do not support resetting an individual hart
    dmcontrol_d.hartreset       = 1'b0;
    dmcontrol_d.setresethaltreq = 1'b0;
    dmcontrol_d.clrresethaltreq = 1'b0;
    dmcontrol_d.zero1           = '0;
    dmcontrol_d.zero0           = '0;
    // Non-writeable, clear only
    dmcontrol_d.ackhavereset    = 1'b0;
    // Both request fields read as zero and are retained per hart.
    dmcontrol_d.haltreq   = 1'b0;
    dmcontrol_d.resumereq = 1'b0;

    // Set a request only for an effective, selectable hart that is halted when
    // the write is accepted. A new request wins over a same-cycle acknowledgement
    if (dmcontrol_write_resumereq && dmcontrol_write_hart_valid &&
        SelectableHarts[dmcontrol_write_hart] &&
        halted_aligned[dmcontrol_write_hart] &&
        !unavailable_aligned[dmcontrol_write_hart] &&
        !dmcontrol_write_haltreq) begin
      resume_pending_d[dmcontrol_write_hart] = 1'b1;
    end

    // A resume request belongs to the debug entry that ended at reset.
    if (dmcontrol_q.ndmreset || dmcontrol_d.ndmreset) begin
      resume_pending_d = '0;
    end
    resume_pending_d &= ~hart_reset_i;

    // Deactivating the debug module clears all pending actions
    if (dmcontrol_write_accepted && !dmcontrol_write_dmactive) begin
      haltreq_d = '0;
      resume_pending_d = '0;
    end
    // WARL behavior of hartsel, depending on NrHarts.
    // If NrHarts = 1 this is just masked to all-zeros.
    {dmcontrol_d.hartselhi, dmcontrol_d.hartsello} &= HartSelMask;
  end

  // The read-only sbcs fields are set on the read path, so they also read
  // correctly while dmactive = 0.
  always_comb begin : p_sbcs_rdata
    sbcs_rdata                  = sbcs_q;
    sbcs_rdata.sbbusy           = dmcontrol_q.dmactive && sbbusy_i;
    if (sbdrain_q) sbcs_rdata.sbaccess = 3'd2;
    sbcs_rdata.sbversion        = 3'd1;
    sbcs_rdata.zero0            = '0;
    sbcs_rdata.sbasize          = $bits(sbcs_rdata.sbasize)'(BusWidth);
    sbcs_rdata.sbaccess128      = logic'(BusWidth >= 32'd128);
    sbcs_rdata.sbaccess64       = logic'(BusWidth >= 32'd64);
    sbcs_rdata.sbaccess32       = logic'(BusWidth >= 32'd32);
    sbcs_rdata.sbaccess16       = logic'(BusWidth >= 32'd16);
    sbcs_rdata.sbaccess8        = logic'(BusWidth >= 32'd8);
  end

  // Hart writes take precedence over DMI writes to the abstract data registers.
  assign data_d = data_valid_i ? data_i : data_d_dmi;

  assign haltreq_o   = haltreq_q;
  assign resumereq_o = resume_pending_q;
  assign dmactive_o  = dmcontrol_q.dmactive;
  assign resethaltreq_o = resethaltreq_q;
  assign cmd_o       = command_q;
  assign cmd_valid_o = cmd_valid_q;
  assign progbuf_o   = progbuf_q;
  assign data_o      = data_q;

  assign resp_queue_pop = dmi_resp_ready_i & ~resp_queue_empty;

  assign ndmreset_o = dmcontrol_q.ndmreset;

  // response FIFO
  fifo_v3 #(
    .dtype            ( logic [$bits(dmi_resp_o)-1:0] ),
    .DEPTH            ( 2                             )
  ) i_fifo (
    .clk_i,
    .rst_ni,
    .flush_i          ( ~dmi_rst_ni          ), // Flush the queue if the DTM is
                                                // reset
    .testmode_i       ( testmode_i           ),
    .full_o           ( resp_queue_full      ),
    .empty_o          ( resp_queue_empty     ),
    .usage_o          (                      ),
    .data_i           ( resp_queue_inp       ),
    .push_i           ( resp_queue_push      ),
    .data_o           ( dmi_resp_o           ),
    .pop_i            ( resp_queue_pop       )
  );

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_regs
    // PoR
    if (!rst_ni) begin
      dmcontrol_q    <= '0;
      // this is the only write-able bit during reset
      cmderr_q       <= dm::CmdErrNone;
      command_q      <= '0;
      cmd_valid_q    <= '0;
      abstractauto_q <= '0;
      progbuf_q      <= '0;
      data_q         <= '0;
      sbcs_q         <= '{default: '0,  sbaccess: 3'd2};
      sbdrain_q      <= '0;
      sbaddr_q       <= '0;
      sbdata_q       <= '0;
      havereset_q    <= '1;
      hart_reset_q   <= '0;
      haltreq_q      <= '0;
      resume_pending_q <= '0;
      resethaltreq_q <= '0;
    end else begin
      sbdrain_q      <= sbdrain_d;
      sbcs_q         <= sbcs_d;
      sbaddr_q       <= sbaddr_d;
      sbdata_q       <= sbdata_d;
      havereset_q    <= SelectableHarts & havereset_d;
      hart_reset_q   <= hart_reset_i;
      // synchronous re-set of debug module, active-low, except for dmactive
      if (!dmcontrol_q.dmactive) begin
        dmcontrol_q.haltreq          <= '0;
        dmcontrol_q.resumereq        <= '0;
        dmcontrol_q.hartreset        <= '0;
        dmcontrol_q.ackhavereset     <= '0;
        dmcontrol_q.zero1            <= '0;
        dmcontrol_q.hasel            <= '0;
        dmcontrol_q.hartsello        <= '0;
        dmcontrol_q.hartselhi        <= '0;
        dmcontrol_q.zero0            <= '0;
        dmcontrol_q.setresethaltreq  <= '0;
        dmcontrol_q.clrresethaltreq  <= '0;
        dmcontrol_q.ndmreset         <= '0;
        haltreq_q                    <= '0;
        resume_pending_q             <= '0;
        resethaltreq_q               <= '0;
        // this is the only write-able bit during reset
        dmcontrol_q.dmactive         <= dmcontrol_d.dmactive;
        cmderr_q                     <= dm::CmdErrNone;
        command_q                    <= '0;
        cmd_valid_q                  <= '0;
        abstractauto_q               <= '0;
        progbuf_q                    <= '0;
        data_q                       <= '0;
      end else begin
        dmcontrol_q                  <= dmcontrol_d;
        haltreq_q                    <= haltreq_d;
        resume_pending_q             <= SelectableHarts & resume_pending_d;
        resethaltreq_q               <= resethaltreq_d;
        cmderr_q                     <= cmderr_d;
        command_q                    <= command_d;
        cmd_valid_q                  <= cmd_valid_d;
        abstractauto_q               <= abstractauto_d;
        progbuf_q                    <= progbuf_d;
        data_q                       <= data_d;
      end
    end
  end

endmodule : dm_csrs
