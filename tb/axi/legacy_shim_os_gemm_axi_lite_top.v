////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Module:        os_gemm_axi_lite_top (test shim, NOT synthesis RTL)
// Description:   Gives gemm_accel_axi_top the old module name and ports, with
//                the AXI4-Stream input tied off, so the unchanged Stage 13
//                testbench (tb/integration/os_axi4lite_gemm_tb.v) can prove the
//                legacy register path still behaves exactly as before.
// Notes:         Compile this INSTEAD of rtl/axi/os_gemm_axi_lite_top.v.
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps
module os_gemm_axi_lite_top #(
    parameter integer ROWS = 4, parameter integer COLS = 4, parameter integer K = 4,
    parameter integer AXI_ADDR_WIDTH = 12,
    parameter integer ADDR_WIDTH = (K <= 1) ? 1 : $clog2(K)
)(
    input  wire s_axi_aclk, input wire s_axi_aresetn,
    input  wire [AXI_ADDR_WIDTH-1:0] s_axi_awaddr, input wire [2:0] s_axi_awprot,
    input  wire s_axi_awvalid, output wire s_axi_awready,
    input  wire [31:0] s_axi_wdata, input wire [3:0] s_axi_wstrb,
    input  wire s_axi_wvalid, output wire s_axi_wready,
    output wire [1:0] s_axi_bresp, output wire s_axi_bvalid, input wire s_axi_bready,
    input  wire [AXI_ADDR_WIDTH-1:0] s_axi_araddr, input wire [2:0] s_axi_arprot,
    input  wire s_axi_arvalid, output wire s_axi_arready,
    output wire [31:0] s_axi_rdata, output wire [1:0] s_axi_rresp,
    output wire s_axi_rvalid, input wire s_axi_rready
);
    wire unused_tready;
    gemm_accel_axi_top #(.ROWS(ROWS), .COLS(COLS), .K(K), .AXI_ADDR_WIDTH(AXI_ADDR_WIDTH)) u (
        .s_axi_aclk(s_axi_aclk), .s_axi_aresetn(s_axi_aresetn),
        .s_axi_awaddr(s_axi_awaddr), .s_axi_awprot(s_axi_awprot),
        .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
        .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb),
        .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
        .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
        .s_axi_araddr(s_axi_araddr), .s_axi_arprot(s_axi_arprot),
        .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
        .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp),
        .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
        .s_axis_tdata(32'd0), .s_axis_tvalid(1'b0), .s_axis_tready(unused_tready),
        .s_axis_tlast(1'b0), .stream_start_o(),
        .m_axis_tdata(), .m_axis_tvalid(), .m_axis_tready(1'b0), .m_axis_tlast()
    );
endmodule
