defmodule MediaCodecs.H264.NALU.PPS do
  @moduledoc """
  Struct describing an H.264 Picture Parameter Set (PPS).
  """

  import MediaCodecs.Helper

  @type t :: %__MODULE__{
          pic_parameter_set_id: non_neg_integer(),
          seq_parameter_set_id: non_neg_integer(),
          entropy_coding_mode_flag: 0 | 1,
          bottom_field_pic_order_in_frame_present_flag: 0 | 1,
          num_slice_groups_minus1: non_neg_integer(),
          num_ref_idx_l0_default_active_minus1: non_neg_integer(),
          num_ref_idx_l1_default_active_minus1: non_neg_integer(),
          weighted_pred_flag: 0 | 1,
          weighted_bipred_idc: 0..3,
          pic_init_qp_minus26: integer(),
          pic_init_qs_minus26: integer(),
          chroma_qp_index_offset: integer(),
          deblocking_filter_control_present_flag: 0 | 1,
          constrained_intra_pred_flag: 0 | 1,
          redundant_pic_cnt_present_flag: 0 | 1
        }

  defstruct [
    :pic_parameter_set_id,
    :seq_parameter_set_id,
    :entropy_coding_mode_flag,
    :bottom_field_pic_order_in_frame_present_flag,
    :num_slice_groups_minus1,
    :num_ref_idx_l0_default_active_minus1,
    :num_ref_idx_l1_default_active_minus1,
    :weighted_pred_flag,
    :weighted_bipred_idc,
    :pic_init_qp_minus26,
    :pic_init_qs_minus26,
    :chroma_qp_index_offset,
    :deblocking_filter_control_present_flag,
    :constrained_intra_pred_flag,
    :redundant_pic_cnt_present_flag
  ]

  @doc """
  Parses a PPS NALU from a binary string.
  """
  @spec parse(nalu :: binary()) :: t()
  def parse(<<_header::8, nal_body::binary>> = _nalu) do
    nal_body
    |> emulation_prevention_remove()
    |> do_parse()
  end

  defp do_parse(data) do
    {pic_parameter_set_id, data} = exp_golomb_uint(data)
    {seq_parameter_set_id, data} = exp_golomb_uint(data)

    <<entropy_coding_mode_flag::1, bottom_field_pic_order_in_frame_present_flag::1,
      data::bitstring>> = data

    {num_slice_groups_minus1, data} = exp_golomb_uint(data)
    data = skip_slice_group_map(data, num_slice_groups_minus1)

    {num_ref_idx_l0_default_active_minus1, data} = exp_golomb_uint(data)
    {num_ref_idx_l1_default_active_minus1, data} = exp_golomb_uint(data)
    <<weighted_pred_flag::1, weighted_bipred_idc::2, data::bitstring>> = data
    {pic_init_qp_minus26, data} = exp_golomb_int(data)
    {pic_init_qs_minus26, data} = exp_golomb_int(data)
    {chroma_qp_index_offset, data} = exp_golomb_int(data)

    <<deblocking_filter_control_present_flag::1, constrained_intra_pred_flag::1,
      redundant_pic_cnt_present_flag::1, _rest::bitstring>> = data

    %__MODULE__{
      pic_parameter_set_id: pic_parameter_set_id,
      seq_parameter_set_id: seq_parameter_set_id,
      entropy_coding_mode_flag: entropy_coding_mode_flag,
      bottom_field_pic_order_in_frame_present_flag: bottom_field_pic_order_in_frame_present_flag,
      num_slice_groups_minus1: num_slice_groups_minus1,
      num_ref_idx_l0_default_active_minus1: num_ref_idx_l0_default_active_minus1,
      num_ref_idx_l1_default_active_minus1: num_ref_idx_l1_default_active_minus1,
      weighted_pred_flag: weighted_pred_flag,
      weighted_bipred_idc: weighted_bipred_idc,
      pic_init_qp_minus26: pic_init_qp_minus26,
      pic_init_qs_minus26: pic_init_qs_minus26,
      chroma_qp_index_offset: chroma_qp_index_offset,
      deblocking_filter_control_present_flag: deblocking_filter_control_present_flag,
      constrained_intra_pred_flag: constrained_intra_pred_flag,
      redundant_pic_cnt_present_flag: redundant_pic_cnt_present_flag
    }
  end

  defp skip_slice_group_map(data, 0), do: data

  defp skip_slice_group_map(data, num_slice_groups_minus1) do
    {slice_group_map_type, data} = exp_golomb_uint(data)

    case slice_group_map_type do
      0 ->
        Enum.reduce(0..num_slice_groups_minus1, data, fn _group, data ->
          data |> exp_golomb_uint() |> elem(1)
        end)

      2 ->
        Enum.reduce(1..num_slice_groups_minus1, data, fn _group, data ->
          {_top_left, data} = exp_golomb_uint(data)
          {_bottom_right, data} = exp_golomb_uint(data)
          data
        end)

      type when type in 3..5 ->
        <<_slice_group_change_direction_flag::1, data::bitstring>> = data
        data |> exp_golomb_uint() |> elem(1)

      6 ->
        {pic_size_in_map_units_minus1, data} = exp_golomb_uint(data)
        # Ceil(Log2(num_slice_groups_minus1 + 1)) is the bit length of num_slice_groups_minus1
        bits = num_slice_groups_minus1 |> Integer.digits(2) |> length()

        <<_slice_group_ids::size((pic_size_in_map_units_minus1 + 1) * bits), data::bitstring>> =
          data

        data

      _type ->
        data
    end
  end
end
