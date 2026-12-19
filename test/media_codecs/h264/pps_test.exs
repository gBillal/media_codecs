defmodule MediaCodecs.H264.PPSTest do
  use ExUnit.Case, async: true

  alias MediaCodecs.H264.NALU.PPS

  test "parses PPS NAL unit" do
    assert %PPS{
             pic_parameter_set_id: 0,
             seq_parameter_set_id: 0,
             entropy_coding_mode_flag: 1,
             bottom_field_pic_order_in_frame_present_flag: 0,
             num_slice_groups_minus1: 0,
             weighted_pred_flag: 0,
             pic_init_qp_minus26: 0,
             deblocking_filter_control_present_flag: 0,
             redundant_pic_cnt_present_flag: 0
           } = PPS.parse(<<103, 238, 56, 128>>)
  end

  test "parses PPS with slice groups" do
    # pps_id 0, sps_id 0, flags 0 0, num_slice_groups_minus1 = 1, slice_group_map_type = 6,
    # pic_size_in_map_units_minus1 = 3, 4 x 1-bit slice_group_id, then the rest of the PPS
    # with redundant_pic_cnt_present_flag = 1
    bits =
      <<1::1, 1::1, 0::2, 0b010::3, 0b00111::5, 0b00100::5, 0b1010::4, 1::1, 1::1, 0::1, 0::2,
        1::1, 1::1, 1::1, 0::1, 0::1, 1::1, 1::1, 0::7>>

    assert %PPS{num_slice_groups_minus1: 1, redundant_pic_cnt_present_flag: 1} =
             PPS.parse(<<0x68, bits::bitstring>>)
  end
end
