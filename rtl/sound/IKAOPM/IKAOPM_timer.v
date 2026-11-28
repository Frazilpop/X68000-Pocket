module IKAOPM_timer (
    //master clock
    input   wire            i_EMUCLK, //emulator master clock

    //core internal reset
    input   wire            i_MRST_n,

    //internal clock
    input   wire            i_phi1_PCEN_n, //positive edge clock enable for emulation
    input   wire            i_phi1_NCEN_n, //negative edge clock enable for emulation

    //timings
    input   wire            i_CYCLE_31,

    //control input
    input   wire    [7:0]   i_CLKA1,
    input   wire    [1:0]   i_CLKA2,
    input   wire    [7:0]   i_CLKB,
    input   wire            i_TIMERA_RUN,
    input   wire            i_TIMERB_RUN,
    input   wire            i_TIMERA_IRQ_EN,
    input   wire            i_TIMERB_IRQ_EN,
    input   wire            i_TIMERA_FRST,
    input   wire            i_TIMERB_FRST,
    input   wire            i_TEST_D2, //test register

    //timer output
    output  wire            o_TIMERA_OVFL,
    output  reg             o_TIMERA_FLAG,
    output  reg             o_TIMERB_FLAG,
    output  reg             o_IRQ_n,

    //a save state's chain, 38 bits: the timers, their prescaler and flags (ss_rst clears them alone)
    input   wire            i_SS_SH,
    input   wire            i_SS_SI,
    output  wire            o_SS_SO,
    input   wire            i_SS_RST
);
wire            ss_c0, ss_c1, ss_c2;



///////////////////////////////////////////////////////////
//////  Clock and reset
////

wire            phi1pcen_n = i_phi1_PCEN_n;
wire            phi1ncen_n = i_phi1_NCEN_n;
wire            mrst_n = i_MRST_n;



///////////////////////////////////////////////////////////
//////  Timer A
////

reg             timera_cnt, timera_ld, timera_rst, timera_ovfl_z;
wire            timera_ovfl;
always @(posedge i_EMUCLK) if(i_SS_RST) begin
    {timera_cnt, timera_ld, timera_rst, timera_ovfl_z} <= 4'b0000;
end
else if(i_SS_SH) begin
    {timera_cnt, timera_ld, timera_rst, timera_ovfl_z} <= {timera_ld, timera_rst, timera_ovfl_z, i_SS_SI};
end
else if(!phi1ncen_n) begin
    timera_cnt <= (i_CYCLE_31 & i_TIMERA_RUN) | i_TEST_D2;
    timera_ld  <= (i_TIMERA_RUN & timera_rst) | timera_ovfl_z; //run reg postive edge detector
    timera_rst <= ~i_TIMERA_RUN;

    timera_ovfl_z <= timera_ovfl;
end

primitive_counter_ss #(.WIDTH(10)) u_timera (
    .i_EMUCLK(i_EMUCLK), .i_PCEN_n(phi1pcen_n), .i_NCEN_n(phi1ncen_n),
    .i_CNT(timera_cnt), .i_LD(timera_ld), .i_RST(~mrst_n | timera_rst),
    .i_D({i_CLKA1, i_CLKA2}), .o_Q(), .o_CO(timera_ovfl),
    .i_SS_SH(i_SS_SH), .i_SS_SI(timera_cnt), .o_SS_SO(ss_c0), .i_SS_RST(i_SS_RST)
);

assign  o_TIMERA_OVFL = timera_ld; //for CSM



///////////////////////////////////////////////////////////
//////  Timer B
////

//Prescaler
reg             timerb_prescaler_cnt, timerb_prescaler_ovfl_z;
wire            timerb_prescaler_ovfl;
always @(posedge i_EMUCLK) if(i_SS_RST) begin
    {timerb_prescaler_cnt, timerb_prescaler_ovfl_z} <= 2'b00;
end
else if(i_SS_SH) begin
    {timerb_prescaler_cnt, timerb_prescaler_ovfl_z} <= {timerb_prescaler_ovfl_z, ss_c0};
end
else if(!phi1ncen_n) begin
    timerb_prescaler_ovfl_z <= timerb_prescaler_ovfl; //save carry

    timerb_prescaler_cnt <= i_CYCLE_31;
end

primitive_counter_ss #(.WIDTH(4)) u_timerb_prescaler (
    .i_EMUCLK(i_EMUCLK), .i_PCEN_n(phi1pcen_n), .i_NCEN_n(phi1ncen_n),
    .i_CNT(timerb_prescaler_cnt), .i_LD(1'b0), .i_RST(~mrst_n),
    .i_D(4'd0), .o_Q(), .o_CO(timerb_prescaler_ovfl),
    .i_SS_SH(i_SS_SH), .i_SS_SI(timerb_prescaler_cnt), .o_SS_SO(ss_c1), .i_SS_RST(i_SS_RST)
);

//Timer B
reg             timerb_cnt, timerb_ld, timerb_rst, timerb_ovfl_z;
wire            timerb_ovfl;
always @(posedge i_EMUCLK) if(i_SS_RST) begin
    {timerb_cnt, timerb_ld, timerb_rst, timerb_ovfl_z} <= 4'b0000;
end
else if(i_SS_SH) begin
    {timerb_cnt, timerb_ld, timerb_rst, timerb_ovfl_z} <= {timerb_ld, timerb_rst, timerb_ovfl_z, ss_c1};
end
else if(!phi1ncen_n) begin
    timerb_cnt <= (timerb_prescaler_ovfl_z & i_TIMERB_RUN) | i_TEST_D2;
    timerb_ld  <= (i_TIMERB_RUN & timerb_rst) | timerb_ovfl_z; //run reg postive edge detector
    timerb_rst <= ~i_TIMERB_RUN;

    timerb_ovfl_z <= timerb_ovfl;
end

primitive_counter_ss #(.WIDTH(8)) u_timerb (
    .i_EMUCLK(i_EMUCLK), .i_PCEN_n(phi1pcen_n), .i_NCEN_n(phi1ncen_n),
    .i_CNT(timerb_cnt), .i_LD(timerb_ld), .i_RST(~mrst_n | timerb_rst),
    .i_D(i_CLKB), .o_Q(), .o_CO(timerb_ovfl),
    .i_SS_SH(i_SS_SH), .i_SS_SI(timerb_cnt), .o_SS_SO(ss_c2), .i_SS_RST(i_SS_RST)
);



///////////////////////////////////////////////////////////
//////  Flag and IRQ generator
////

always @(posedge i_EMUCLK) if(i_SS_RST) begin
    {o_TIMERA_FLAG, o_TIMERB_FLAG, o_IRQ_n} <= 3'b001;
end
else if(i_SS_SH) begin
    {o_TIMERA_FLAG, o_TIMERB_FLAG, o_IRQ_n} <= {o_TIMERB_FLAG, o_IRQ_n, ss_c2};
end
else if(!phi1ncen_n) begin
    if(~mrst_n || i_TIMERA_FRST) begin
        o_TIMERA_FLAG <= 1'b0;
    end
    else begin
        o_TIMERA_FLAG <= timera_ovfl_z | o_TIMERA_FLAG;
    end

    if(~mrst_n || i_TIMERB_FRST) begin
        o_TIMERB_FLAG <= 1'b0;
    end
    else begin
        o_TIMERB_FLAG <= timerb_ovfl_z | o_TIMERB_FLAG;
    end

    o_IRQ_n <= ~((o_TIMERA_FLAG & i_TIMERA_IRQ_EN) | (o_TIMERB_FLAG & i_TIMERB_IRQ_EN));
end

assign  o_SS_SO = o_TIMERA_FLAG;

endmodule