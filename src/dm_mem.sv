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
* File:   dm_mem.sv
* Author: Florian Zaruba <zarubaf@iis.ee.ethz.ch>
* Date:   11.7.2018
*
* Description: Memory module for execution-based debug clients
*
*/

module dm_mem #(
  parameter int unsigned        NrHarts          =  1,
  parameter int unsigned        BusWidth         = 32,
  parameter logic [NrHarts-1:0] SelectableHarts  = {NrHarts{1'b1}},
  parameter int unsigned        DmBaseAddress          = '0,
  // Maximum width supported by Access Register commands; must be 32 or 64.
  parameter int unsigned        MaxRegisterAccessWidth = BusWidth
) (
  input  logic                             clk_i,       // Clock
  input  logic                             rst_ni,      // debug module reset
  input  logic                             dmactive_i,  // debug module is active

  output logic [NrHarts-1:0]               debug_req_o,
  input  logic                             ndmreset_i,
  input  logic [19:0]                      hartsel_i,
  input  logic [NrHarts-1:0]               unavailable_i,
  input  logic [NrHarts-1:0]               hart_reset_i,
  // from Ctrl and Status register
  input  logic [NrHarts-1:0]               haltreq_i,
  input  logic [NrHarts-1:0]               resethaltreq_i,   // halt-on-reset armed, per hart
  input  logic [NrHarts-1:0]               resumereq_i,
  // Clears stale acknowledgements before new resume requests
  input  logic [NrHarts-1:0]               clear_resumeack_i,

  // state bits
  output logic [NrHarts-1:0]               halted_o,    // hart acknowledge halt
  output logic [NrHarts-1:0]               resuming_o,  // hart is resuming

  input  logic [dm::ProgBufSize-1:0][31:0] progbuf_i,    // program buffer to expose

  input  logic [dm::DataCount-1:0][31:0]   data_i,       // data in
  output logic [dm::DataCount-1:0][31:0]   data_o,       // data out
  output logic                             data_valid_o, // data out is valid
  // abstract command interface
  input  logic                             cmd_valid_i,
  input  dm::command_t                     cmd_i,
  output logic                             cmderror_valid_o,
  output dm::cmderr_e                      cmderror_o,
  output logic                             cmdbusy_o,
  // data interface

  // SRAM interface
  input  logic                             req_i,
  input  logic                             we_i,
  input  logic [BusWidth-1:0]              addr_i,
  input  logic [BusWidth-1:0]              wdata_i,
  input  logic [BusWidth/8-1:0]            be_i,
  output logic [BusWidth-1:0]              rdata_o
);
  localparam int unsigned DbgAddressBits = 12;
  localparam int unsigned DataIndexWidth = $clog2(dm::DataCount);
  localparam int unsigned HartSelLen     = (NrHarts == 1) ? 1 : $clog2(NrHarts);
  localparam int unsigned NrHartsAligned = 2**HartSelLen;
  localparam int unsigned MaxAar         = (MaxRegisterAccessWidth == 64) ? 4 : 3;
  localparam bit          HasSndScratch  = (DmBaseAddress != 0);
  // Depending on whether we are at the zero page or not we either use `x0` or `x10/a0`
  localparam logic [4:0]  LoadBaseAddr   = (DmBaseAddress == 0) ? 5'd0 : 5'd10;

  localparam logic [DbgAddressBits-1:0] DataBaseAddr        = (dm::DataAddr);
  localparam logic [DbgAddressBits-1:0] DataEndAddr         = (dm::DataAddr + 4*dm::DataCount - 1);
  localparam logic [DbgAddressBits-1:0] ProgBufBaseAddr     = (dm::DataAddr - 4*dm::ProgBufSize);
  localparam logic [DbgAddressBits-1:0] ProgBufEndAddr      = (dm::DataAddr - 1);
  localparam logic [DbgAddressBits-1:0] AbstractCmdBaseAddr = (ProgBufBaseAddr - 4*10);
  localparam logic [DbgAddressBits-1:0] AbstractCmdEndAddr  = (ProgBufBaseAddr - 1);

  localparam logic [DbgAddressBits-1:0] WhereToAddr   = 'h300;
  localparam logic [DbgAddressBits-1:0] FlagsBaseAddr = 'h400;
  localparam logic [DbgAddressBits-1:0] FlagsEndAddr  = 'h7FF;

  localparam logic [DbgAddressBits-1:0] HaltedAddr    = 'h100;
  localparam logic [DbgAddressBits-1:0] GoingAddr     = 'h108;
  localparam logic [DbgAddressBits-1:0] ResumingAddr  = 'h110;
  localparam logic [DbgAddressBits-1:0] ExceptionAddr = 'h118;

  initial begin : p_validate_max_register_access_width
    assert (MaxRegisterAccessWidth == 32 || MaxRegisterAccessWidth == 64) else
      $fatal(1, "MaxRegisterAccessWidth must be 32 or 64.");
  end

  // Each hart polls its own flag byte in 0x400-0x7ff, so at most 1024 harts fit
  initial begin : p_validate_nr_harts
    assert (NrHarts <= 1024) else
      $fatal(1, "NrHarts must be at most 1024.");
  end

  logic [dm::ProgBufSize/2-1:0][63:0]   progbuf;
  logic [7:0][63:0]   abstract_cmd;
  logic [NrHarts-1:0] halted_d, halted_q;
  logic [NrHarts-1:0] resuming_d, resuming_q;
  logic [NrHarts-1:0] resethaltpend_d, resethaltpend_q;
  logic               go, going;

  logic exception;
  logic unsupported_command, missing_register;

  logic [63:0] rom_rdata;
  logic [63:0] rdata_d, rdata_q;
  logic        word_enable32_q;

  logic [HartSelLen-1:0] hartsel, wdata_hartsel;
  logic [HartSelLen-1:0] cmd_hartsel_d, cmd_hartsel_q;
  logic                  wdata_hartsel_valid;
  logic [DbgAddressBits-1:0] flags_hart_idx;

  assign hartsel             = hartsel_i[HartSelLen-1:0];
  assign wdata_hartsel       = wdata_i[HartSelLen-1:0];
  // Flag stores carry the hart ID in the low word
  assign wdata_hartsel_valid = &be_i[3:0] && wdata_i[31:0] <= 32'(NrHarts - 1);
  assign flags_hart_idx      = {addr_i[DbgAddressBits-1:3], 3'b0} - FlagsBaseAddr;

  logic [NrHartsAligned-1:0] resumereq_aligned, halted_q_aligned, halted_aligned;
  logic [NrHartsAligned-1:0] hart_reset_aligned;

  assign resumereq_aligned       = NrHartsAligned'(resumereq_i);

  assign hart_reset_aligned      = NrHartsAligned'(hart_reset_i);
  assign halted_q_aligned        = NrHartsAligned'(halted_q) & ~NrHartsAligned'(unavailable_i) &
                                   ~hart_reset_aligned;

  // distinguish whether we need to forward data from the ROM or the FSM
  // latch the address for this
  logic fwd_rom_d, fwd_rom_q;
  dm::ac_ar_cmd_t ac_ar;

  // Abstract Command Access Register
  assign ac_ar       = dm::ac_ar_cmd_t'(cmd_i.control);
  assign debug_req_o = haltreq_i | resethaltpend_q;
  assign halted_o    = halted_q;
  assign resuming_o  = resuming_q;

  // Halt-on-reset: arm while a hart is held in ndmreset with resethaltreq set; hold debug_req
  // across reset deassert until the hart enters debug (reports halted), then clear. Clearing
  // resethaltreq also cancels a pending halt.
  always_comb begin : p_resethalt
    resethaltpend_d = resethaltpend_q;
    for (int unsigned h = 0; h < NrHarts; h++) begin
      if (ndmreset_i && resethaltreq_i[h]) begin
        resethaltpend_d[h] = 1'b1;
      end else if (halted_q[h] || !resethaltreq_i[h]) begin
        resethaltpend_d[h] = 1'b0;
      end
    end
  end

  // reshape progbuf
  assign progbuf = progbuf_i;

  typedef enum logic [2:0] {
    Idle, Go, CmdExecuting, GoProgBuf, ProgBufExecuting, CmdException
  } state_e;
  state_e state_d, state_q;

  // hart ctrl queue
  always_comb begin : p_hart_ctrl_queue
    cmderror_valid_o = 1'b0;
    cmderror_o       = dm::CmdErrNone;
    state_d          = state_q;
    cmd_hartsel_d    = cmd_hartsel_q;
    go               = 1'b0;
    cmdbusy_o        = 1'b1;

    unique case (state_q)
      Idle: begin
        cmdbusy_o = 1'b0;
        if (cmd_valid_i && halted_q_aligned[hartsel] &&
            !resumereq_aligned[hartsel] && !unsupported_command) begin
          // give the go signal
          state_d = !ac_ar.transfer && ac_ar.postexec ? GoProgBuf : Go;
          cmd_hartsel_d = hartsel;
        end else if (cmd_valid_i) begin
          // hart must be halted for all requests
          cmderror_valid_o = 1'b1;
          cmderror_o = dm::CmdErrorHaltResume;
        end
      end

      Go, GoProgBuf: begin
        go = 1'b1;
        if (going) state_d = (state_q == Go) ? CmdExecuting : ProgBufExecuting;
      end

      CmdExecuting, ProgBufExecuting, CmdException: begin
        // A successful transfer returns through the ROM before starting the program buffer.
        if (exception) begin
          state_d = CmdException;
        end else if (halted_aligned[cmd_hartsel_q]) begin
          state_d = (state_q == CmdExecuting && ac_ar.postexec) ? GoProgBuf : Idle;
        end
      end

      default: ;
    endcase

    // only signal once that cmd is unsupported so that we can clear cmderr
    // in subsequent writes to abstractcs
    if (unsupported_command && cmd_valid_i) begin
      cmderror_valid_o = 1'b1;
      cmderror_o = missing_register ? dm::CmdErrorException : dm::CmdErrNotSupported;
    end

    // An exception store outside a command is stray and must not set cmderr
    if (exception && state_q != Idle) begin
      cmderror_valid_o = 1'b1;
      cmderror_o = dm::CmdErrorException;
    end

    // A command cut off by reset must not report success with stale results
    if (state_q != Idle && (ndmreset_i || hart_reset_aligned[cmd_hartsel_q])) begin
      cmderror_valid_o = 1'b1;
      cmderror_o       = dm::CmdErrorHaltResume;
      state_d          = Idle;
      go               = 1'b0;
    end

    if (!dmactive_i || ndmreset_i) begin
      state_d = Idle;
      go      = 1'b0;
    end
  end

  // word mux for 32bit and 64bit buses
  logic [63:0] word_mux;
  assign word_mux = (fwd_rom_q) ? rom_rdata : rdata_q;

  if (BusWidth == 64) begin : gen_word_mux64
    assign rdata_o = word_mux;
  end else begin : gen_word_mux32
    assign rdata_o = (word_enable32_q) ? word_mux[32 +: 32] : word_mux[0 +: 32];
  end

  // read/write logic
  logic [dm::DataCount-1:0][31:0] data_bits;
  logic [DataIndexWidth-1:0] data_reg_idx;
  logic [7:0][7:0] rdata;

  // Forward writes from the hart to the abstract data registers.
  // VCS Xprop cannot instrument case-inside range items (see PR #150).
  always_comb (* xprop_off *) begin : p_data_write
    data_bits    = data_i;
    data_reg_idx = DataIndexWidth'(
        addr_i[DbgAddressBits-1:2] - DataBaseAddr[DbgAddressBits-1:2]
    );
    // On a 64-bit bus the byte enables select the word within the beat.
    if (BusWidth == 64) data_reg_idx[0] = 1'b0;
    data_valid_o = 1'b0;

    if (req_i && we_i) begin
      unique case (addr_i[DbgAddressBits-1:0]) inside
        [DataBaseAddr:DataEndAddr]: begin
          data_valid_o = 1'b1;
          for (int unsigned byte_idx = 0; byte_idx < $bits(be_i); byte_idx++) begin
            if (be_i[byte_idx] &&
                (data_reg_idx + byte_idx / 4) < dm::DataCount) begin
              data_bits[data_reg_idx + byte_idx / 4][(byte_idx % 4) * 8 +: 8] =
                  wdata_i[byte_idx * 8 +: 8];
            end
          end
        end
        default: ;
      endcase
    end

    data_o = data_bits;
  end

  // Track resume acknowledgements with hart writes taking priority over clear requests
  always_comb begin : p_resuming
    resuming_d = resuming_q;

    resuming_d &= ~clear_resumeack_i;

    if (req_i && we_i && addr_i[DbgAddressBits-1:0] == ResumingAddr &&
        wdata_hartsel_valid) begin
      resuming_d[wdata_hartsel] = 1'b1;
    end

    if (!dmactive_i) begin
      resuming_d = '0;
    end
  end

  // VCS Xprop cannot instrument case-inside range items (see PR #150).
  always_comb (* xprop_off *) begin : p_rw_logic

    halted_d = halted_q;
    rdata_d  = rdata_q;
    rdata    = '0;

    exception      = 1'b0;
    halted_aligned = '0;
    going          = 1'b0;

    // we've got a new request
    if (req_i) begin
      // this is a write
      if (we_i) begin
        unique case (addr_i[DbgAddressBits-1:0]) inside
          HaltedAddr: begin
            if (wdata_hartsel_valid) begin
              halted_aligned[wdata_hartsel] = 1'b1;
              halted_d[wdata_hartsel] = 1'b1;
            end
          end
          GoingAddr: going = &be_i[3:0];
          ResumingAddr: begin
            // clear the halted flag as the hart resumed execution
            if (wdata_hartsel_valid) begin
              halted_d[wdata_hartsel] = 1'b0;
            end
          end
          // an exception occurred during execution
          ExceptionAddr: exception = &be_i[3:0];
          default ;
        endcase

      // this is a read
      end else begin
        unique case (addr_i[DbgAddressBits-1:0]) inside
          // variable ROM content
          WhereToAddr: begin
            // variable jump to abstract cmd, program_buffer or resume
            if (wdata_hartsel_valid && resumereq_aligned[wdata_hartsel]) begin
              rdata_d = {32'b0, dm::jal('0, 21'(dm::ResumeAddress[11:0])-21'(WhereToAddr))};
            end

            // there is a command active so jump there
            if (cmdbusy_o) begin
              if (state_q inside {GoProgBuf, ProgBufExecuting}) begin
                rdata_d = {32'b0, dm::jal('0, 21'(ProgBufBaseAddr)-21'(WhereToAddr))};
              // this is a legit abstract cmd -> execute it
              end else begin
                rdata_d = {32'b0, dm::jal('0, 21'(AbstractCmdBaseAddr)-21'(WhereToAddr))};
              end
            end
          end

          [DataBaseAddr:DataEndAddr]: begin
            rdata_d = {
                      data_i[DataIndexWidth'(
                          ((addr_i[DbgAddressBits-1:3] -
                            DataBaseAddr[DbgAddressBits-1:3]) << 1) + 1'b1)],
                      data_i[DataIndexWidth'(
                          ((addr_i[DbgAddressBits-1:3] -
                            DataBaseAddr[DbgAddressBits-1:3]) << 1))]
                      };
          end

          [ProgBufBaseAddr:ProgBufEndAddr]: begin
            rdata_d = progbuf[$clog2(dm::ProgBufSize)'(addr_i[DbgAddressBits-1:3] -
                          ProgBufBaseAddr[DbgAddressBits-1:3])];
          end

          // two slots for abstract command
          [AbstractCmdBaseAddr:AbstractCmdEndAddr]: begin
            // return the correct address index
            rdata_d = abstract_cmd[3'(addr_i[DbgAddressBits-1:3] -
                           AbstractCmdBaseAddr[DbgAddressBits-1:3])];
          end
          // harts are polling for flags here
          [FlagsBaseAddr:FlagsEndAddr]: begin
            // Fill every byte lane, as hosts may present word-aligned addresses with byte enables
            for (int unsigned lane = 0; lane < 8; lane++) begin
              logic [HartSelLen-1:0] flags_hart;
              flags_hart = HartSelLen'(flags_hart_idx + DbgAddressBits'(lane));
              if (32'(flags_hart_idx) + lane <= NrHarts - 1) begin
                rdata[lane] = {
                  6'b0,
                  resumereq_aligned[flags_hart] && dmactive_i && !ndmreset_i,
                  go && dmactive_i && flags_hart == cmd_hartsel_q
                };
              end
            end
            rdata_d = rdata;
          end
          default: ;
        endcase
      end
    end

    if (ndmreset_i) begin
      // When harts are reset, they are not halted.
      halted_d = '0;
    end
    halted_d &= ~hart_reset_i;
  end

  always_comb begin : p_abstract_cmd_rom
    // this abstract command is currently unsupported
    unsupported_command = 1'b0;
    missing_register    = 1'b0;
    // default memory
    // if ac_ar.transfer is not set then we can take a shortcut to the program buffer
    abstract_cmd[0][31:0]  = dm::illegal();
    // load debug module base address into a0, this is shared among all commands
    abstract_cmd[0][63:32] = HasSndScratch ? dm::auipc(5'd10, '0) : dm::nop();
    // clr lowest 12b -> DM base offset
    abstract_cmd[1][31:0]  = HasSndScratch ? dm::srli(5'd10, 5'd10, 6'd12) : dm::nop();
    abstract_cmd[1][63:32] = HasSndScratch ? dm::slli(5'd10, 5'd10, 6'd12) : dm::nop();
    abstract_cmd[2][31:0]  = dm::nop();
    abstract_cmd[2][63:32] = dm::nop();
    abstract_cmd[3][31:0]  = dm::nop();
    abstract_cmd[3][63:32] = dm::nop();
    abstract_cmd[4][31:0]  = HasSndScratch ? dm::csrr(dm::CSR_DSCRATCH1, 5'd10) : dm::nop();
    abstract_cmd[4][63:32] = dm::ebreak();
    abstract_cmd[7:5]      = '0;

    // this depends on the command being executed
    unique case (cmd_i.cmdtype)
      // --------------------
      // Access Register
      // --------------------
      dm::AccessRegister: begin
        if (ac_ar.aarpostincrement || (ac_ar.transfer &&
            (ac_ar.aarsize < 3'd2 || 32'(ac_ar.aarsize) >= MaxAar ||
             ac_ar.regno == 16'(dm::CSR_DSCRATCH0) ||
             (HasSndScratch && ac_ar.regno == 16'(dm::CSR_DSCRATCH1))))) begin
          unsupported_command = 1'b1;
          abstract_cmd[0][31:0] = dm::ebreak();
        end else if (ac_ar.transfer && ac_ar.regno > 16'h103f) begin
          // Reserved and custom regno values name no register (Debug 0.13.2 §3.6.1.1)
          unsupported_command   = 1'b1;
          missing_register      = 1'b1;
          abstract_cmd[0][31:0] = dm::ebreak();
        end else if (!ac_ar.transfer) begin
          abstract_cmd[0][31:0] = dm::ebreak();
        end else if (ac_ar.write) begin
          // store a0 in dscratch1
          abstract_cmd[0][31:0] = HasSndScratch ? dm::csrw(dm::CSR_DSCRATCH1, 5'd10) : dm::nop();
          if (HasSndScratch && ac_ar.regno == 16'h100a) begin
            // store s0 in dscratch
            abstract_cmd[2][31:0]  = dm::csrw(dm::CSR_DSCRATCH0, 5'd8);
            // load from data register
            abstract_cmd[2][63:32] = dm::load(ac_ar.aarsize, 5'd8, LoadBaseAddr, dm::DataAddr);
            // and store it in the corresponding CSR
            abstract_cmd[3][31:0]  = dm::csrw(dm::CSR_DSCRATCH1, 5'd8);
            // restore s0 again from dscratch
            abstract_cmd[3][63:32] = dm::csrr(dm::CSR_DSCRATCH0, 5'd8);
          // GPR/FPR access
          end else if (ac_ar.regno[12]) begin
            // determine whether we want to access the floating point register or not
            if (ac_ar.regno[5]) begin
              abstract_cmd[2][31:0] =
                  dm::float_load(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr);
            end else begin
              abstract_cmd[2][31:0] =
                  dm::load(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr);
            end
          // CSR access
          end else begin
            // data register to CSR
            // store s0 in dscratch
            abstract_cmd[2][31:0]  = dm::csrw(dm::CSR_DSCRATCH0, 5'd8);
            // load from data register
            abstract_cmd[2][63:32] = dm::load(ac_ar.aarsize, 5'd8, LoadBaseAddr, dm::DataAddr);
            // and store it in the corresponding CSR
            abstract_cmd[3][31:0]  = dm::csrw(dm::csr_reg_t'(ac_ar.regno[11:0]), 5'd8);
            // restore s0 again from dscratch
            abstract_cmd[3][63:32] = dm::csrr(dm::CSR_DSCRATCH0, 5'd8);
          end
        end else begin
          // store a0 in dscratch1
          abstract_cmd[0][31:0]  = HasSndScratch ?
                                   dm::csrw(dm::CSR_DSCRATCH1, LoadBaseAddr) :
                                   dm::nop();
          if (HasSndScratch && ac_ar.regno == 16'h100a) begin
            // store s0 in dscratch
            abstract_cmd[2][31:0]  = dm::csrw(dm::CSR_DSCRATCH0, 5'd8);
            // read value from CSR into s0
            abstract_cmd[2][63:32] = dm::csrr(dm::CSR_DSCRATCH1, 5'd8);
            // and store s0 into data section
            abstract_cmd[3][31:0]  = dm::store(ac_ar.aarsize, 5'd8, LoadBaseAddr, dm::DataAddr);
            // restore s0 again from dscratch
            abstract_cmd[3][63:32] = dm::csrr(dm::CSR_DSCRATCH0, 5'd8);
          // GPR/FPR access
          end else if (ac_ar.regno[12]) begin
            // determine whether we want to access the floating point register or not
            if (ac_ar.regno[5]) begin
              abstract_cmd[2][31:0] =
                  dm::float_store(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr);
            end else begin
              abstract_cmd[2][31:0] =
                  dm::store(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr);
            end
          // CSR access
          end else begin
            // CSR register to data
            // store s0 in dscratch
            abstract_cmd[2][31:0]  = dm::csrw(dm::CSR_DSCRATCH0, 5'd8);
            // read value from CSR into s0
            abstract_cmd[2][63:32] = dm::csrr(dm::csr_reg_t'(ac_ar.regno[11:0]), 5'd8);
            // and store s0 into data section
            abstract_cmd[3][31:0]  = dm::store(ac_ar.aarsize, 5'd8, LoadBaseAddr, dm::DataAddr);
            // restore s0 again from dscratch
            abstract_cmd[3][63:32] = dm::csrr(dm::CSR_DSCRATCH0, 5'd8);
          end
        end
      end
      // not supported at the moment
      // dm::QuickAccess:;
      // dm::AccessMemory:;
      default: begin
        abstract_cmd[0][31:0] = dm::ebreak();
        unsupported_command = 1'b1;
      end
    endcase
  end

  logic [63:0] rom_addr;
  always_comb begin
    rom_addr = 64'(addr_i);
    // Select the handler before Go so the Going store never changes the instruction stream.
    if (state_q inside {GoProgBuf, ProgBufExecuting} &&
        addr_i[DbgAddressBits-1:0] == dm::ExceptionAddress[11:0]) begin
      rom_addr = dm::ExceptionAddress + 8;
    end
  end

  // Depending on whether the debug module is located
  // at the zero page we can instantiate a simplified version
  // which only requires one scratch register per hart.
  // For all other cases we need to set aside
  // two registers per hart, hence we also need
  // two scratch registers.
  if (HasSndScratch) begin : gen_rom_snd_scratch
    debug_rom i_debug_rom (
      .clk_i,
      .rst_ni,
      .req_i,
      .addr_i  ( rom_addr  ),
      .rdata_o ( rom_rdata )
    );
  end else begin : gen_rom_one_scratch
    // It uses the zero register (`x0`) as the base
    // for its loads. The zero register does not need to
    // be saved.
    debug_rom_one_scratch i_debug_rom (
      .clk_i,
      .rst_ni,
      .req_i,
      .addr_i  ( rom_addr  ),
      .rdata_o ( rom_rdata )
    );
  end

  // ROM starts at the HaltAddress of the core e.g.: it immediately jumps to
  // the ROM base address
  assign fwd_rom_d = logic'(addr_i[DbgAddressBits-1:0] >= dm::HaltAddress[DbgAddressBits-1:0]);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_regs
    if (!rst_ni) begin
      cmd_hartsel_q <= '0;
    end else begin
      cmd_hartsel_q <= cmd_hartsel_d;
    end
    if (!rst_ni) begin
      fwd_rom_q       <= 1'b0;
      rdata_q         <= '0;
      state_q         <= Idle;
      word_enable32_q <= 1'b0;
    end else begin
      fwd_rom_q       <= fwd_rom_d;
      rdata_q         <= rdata_d;
      state_q         <= state_d;
      word_enable32_q <= addr_i[2];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      halted_q   <= '0;
      resuming_q <= '0;
      resethaltpend_q <= '0;
    end else begin
      halted_q        <= SelectableHarts & halted_d;
      resuming_q      <= SelectableHarts & resuming_d;
      resethaltpend_q <= SelectableHarts & resethaltpend_d;
    end
  end

endmodule : dm_mem
