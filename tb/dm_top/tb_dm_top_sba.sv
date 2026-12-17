// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

module tb_dm_top_sba;
  logic clk = 0;
  logic rst_n, valid, ready, resp_valid, ndmreset;
  dm::dmi_req_t req;
  dm::dmi_resp_t resp;
  logic bus_req, bus_we, grant, rvalid, err, other_err;
  logic [31:0] rdata;

  always #5ns clk = ~clk;

  dm_top dut (
    .clk_i(clk), .rst_ni(rst_n), .next_dm_addr_i('0), .testmode_i('0),
    .ndmreset_o(ndmreset), .hart_reset_i('0), .dmactive_o(), .debug_req_o(),
    .unavailable_i('0), .hartinfo_i('0),
    .slave_req_i('0), .slave_we_i('0), .slave_addr_i('0), .slave_be_i('0),
    .slave_wdata_i('0), .slave_rdata_o(),
    .master_req_o(bus_req), .master_add_o(), .master_we_o(bus_we),
    .master_wdata_o(), .master_be_o(), .master_gnt_i(grant),
    .master_r_valid_i(rvalid), .master_r_err_i(err), .master_r_other_err_i(other_err),
    .master_r_rdata_i(rdata),
    .dmi_rst_ni(rst_n), .dmi_req_valid_i(valid), .dmi_req_ready_o(ready),
    .dmi_req_i(req), .dmi_resp_valid_o(resp_valid), .dmi_resp_ready_i(1'b1),
    .dmi_resp_o(resp)
  );

  task automatic dmi(input dm::dtm_op_e op, input dm::dm_csr_e addr, input logic [31:0] data);
    @(negedge clk);
    req = '{op: op, addr: addr[6:0], data: data};
    valid = 1;
    @(posedge clk);
    if (!ready) $fatal(1, "DMI request stalled");
    @(negedge clk);
    valid = 0;
    if (!resp_valid || resp.resp != dm::DTM_SUCCESS) $fatal(1, "DMI access failed");
    if (op == dm::DTM_READ && resp.data !== data) begin
      $fatal(1, "DMI %h returned %h, expected %h", addr, resp.data, data);
    end
  endtask

  initial begin
    dm::sbcs_t sbcs;
    rst_n = 0;
    valid = 0;
    req = '0;
    grant = 0;
    rvalid = 0;
    err = 0;
    other_err = 0;
    rdata = '0;
    repeat (3) @(negedge clk);
    rst_n = 1;
    dmi(dm::DTM_WRITE, dm::DMControl, 1);
    // Clearing dmactive resets ndmreset with the rest of the DM
    dmi(dm::DTM_WRITE, dm::DMControl, 'h2);
    if (ndmreset) $fatal(1, "Clearing dmactive pulsed ndmreset");
    dmi(dm::DTM_WRITE, dm::DMControl, 1);
    for (int mode = 0; mode < 3; mode++) begin
      for (int fault = 0; fault < 3; fault++) begin
        sbcs = '0;
        sbcs.sbaccess = 2;
        sbcs.sbautoincrement = 1;
        sbcs.sbreadonaddr = mode == 1;
        sbcs.sbreadondata = mode == 2;
        dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
        dmi(dm::DTM_WRITE, dm::SBAddress0, 'h100);
        if (mode == 0) dmi(dm::DTM_WRITE, dm::SBData0, 'h1234);
        if (mode == 2) dmi(dm::DTM_READ, dm::SBData0, 32'hdead_beef);
        if (!bus_req || bus_we != (mode == 0)) $fatal(1, "Missing or wrong bus request");
        grant = 1;
        @(negedge clk);
        grant = 0;
        err = fault == 1;
        other_err = fault == 2;
        rdata = fault == 0 ? 32'hdead_beef : 32'hbad0_dada;
        rvalid = 1;
        @(negedge clk);
        rvalid = 0;
        dmi(dm::DTM_READ, dm::SBAddress0, fault == 0 || mode == 2 ? 'h104 : 'h100);
        sbcs.sbversion = 1;
        sbcs.sbasize = 32;
        sbcs.sbaccess32 = 1;
        sbcs.sbaccess16 = 1;
        sbcs.sbaccess8 = 1;
        sbcs.sberror = fault == 0 ? 0 : fault == 1 ? 2 : 7;
        dmi(dm::DTM_READ, dm::SBCS, sbcs);
        if (fault != 0) begin
          sbcs.sberror = 1;
          dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
          sbcs.sberror = fault == 1 ? 2 : 6;
          dmi(dm::DTM_READ, dm::SBCS, sbcs);
          dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
        end
        sbcs.sbreadondata = 0;
        sbcs.sbautoincrement = 0;
        dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
        dmi(dm::DTM_READ, dm::SBData0, mode == 0 ? 'h1234 : 32'hdead_beef);
      end
    end
    // Without sbreadondata, an sbdata0 read only increments sbaddress
    sbcs.sbautoincrement = 1;
    dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
    dmi(dm::DTM_WRITE, dm::SBAddress0, 'h200);
    dmi(dm::DTM_READ, dm::SBData0, 32'hdead_beef);
    if (bus_req) $fatal(1, "sbdata0 read started a bus access");
    dmi(dm::DTM_READ, dm::SBAddress0, 'h204);
    // sbbusyerror blocks bus accesses and increments, but sbaddress0 writes and sbdata0 reads work
    err = 0;
    other_err = 0;
    rdata = 'h5678;
    sbcs.sberror = 0;
    sbcs.sbautoincrement = 0;
    dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
    dmi(dm::DTM_WRITE, dm::SBData0, 'h5678);
    dmi(dm::DTM_WRITE, dm::SBData0, 'h9abc);
    grant = 1;
    @(negedge clk);
    grant = 0;
    rvalid = 1;
    @(negedge clk);
    rvalid = 0;
    sbcs.sbbusyerror = 1;
    dmi(dm::DTM_READ, dm::SBCS, sbcs);
    sbcs.sbbusyerror = 0;
    sbcs.sbreadonaddr = 1;
    sbcs.sbautoincrement = 1;
    dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
    dmi(dm::DTM_WRITE, dm::SBAddress0, 'h300);
    if (bus_req) $fatal(1, "sbaddress0 write started a bus access despite sbbusyerror");
    dmi(dm::DTM_READ, dm::SBAddress0, 'h300);
    dmi(dm::DTM_READ, dm::SBData0, 'h5678);
    dmi(dm::DTM_READ, dm::SBAddress0, 'h300);
    sbcs.sbbusyerror = 1;
    sbcs.sbreadonaddr = 0;
    sbcs.sbautoincrement = 0;
    dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
    sbcs.sbbusyerror = 0;
    // A misaligned write sets sberror, after which sbdata0 writes do nothing
    dmi(dm::DTM_WRITE, dm::SBAddress0, 'h301);
    dmi(dm::DTM_WRITE, dm::SBData0, 'h1111);
    sbcs.sberror = 3;
    dmi(dm::DTM_READ, dm::SBCS, sbcs);
    dmi(dm::DTM_WRITE, dm::SBAddress0, 'h300);
    dmi(dm::DTM_WRITE, dm::SBData0, 'h2222);
    if (bus_req) $fatal(1, "sbdata0 write started a bus access despite sberror");
    dmi(dm::DTM_READ, dm::SBData0, 'h1111);
    // A misaligned read triggered by sbdata0 still increments sbaddress
    sbcs.sbreadondata = 1;
    sbcs.sbautoincrement = 1;
    dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
    sbcs.sberror = 0;
    dmi(dm::DTM_WRITE, dm::SBAddress0, 'h301);
    dmi(dm::DTM_READ, dm::SBData0, 'h1111);
    dmi(dm::DTM_READ, dm::SBAddress0, 'h305);
    // A plain sbdata0 read increments for any size, and an unsupported size outranks misalignment
    sbcs.sberror = 3;
    sbcs.sbreadondata = 0;
    sbcs.sbaccess = 3;
    dmi(dm::DTM_WRITE, dm::SBCS, sbcs);
    sbcs.sberror = 0;
    dmi(dm::DTM_READ, dm::SBData0, 'h1111);
    dmi(dm::DTM_READ, dm::SBAddress0, 'h30d);
    dmi(dm::DTM_WRITE, dm::SBData0, 'h3333);
    sbcs.sberror = 4;
    dmi(dm::DTM_READ, dm::SBCS, sbcs);
    $display("tb_dm_top_sba: passed");
    $finish;
  end
endmodule
