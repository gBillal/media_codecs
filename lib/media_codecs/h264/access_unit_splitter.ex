defmodule MediaCodecs.H264.AccessUnitSplitter do
  @moduledoc """
  Module responsible for splitting a stream of H264 NAL units into access units.

  Based on https://github.com/membraneframework/membrane_h26x_plugin/blob/v0.10.5/lib/membrane_h264_plugin/h264/au_splitter.ex
  """

  require Logger

  alias MediaCodecs.H264.NALU
  alias MediaCodecs.H264.NALU.SPS

  @type access_unit :: [binary()]

  @type t :: %__MODULE__{
          access_unit: access_unit(),
          stage: :first | :second | :end_of_seq,
          previous_nalu: NALU.t() | nil,
          pending_prefix: binary() | nil,
          sps: %{non_neg_integer() => {binary(), NALU.t()}},
          pps: %{non_neg_integer() => NALU.t()}
        }

  defstruct access_unit: [],
            stage: :first,
            previous_nalu: nil,
            pending_prefix: nil,
            sps: %{},
            pps: %{}

  # 7.4.1.2.3: the first of these NAL units after the last VCL NAL unit
  # of a primary coded picture starts a new access unit (types 16..18 are checked on the raw type).
  @nalu_types_at_au_beginning [:sps, :pps, :aud, :sei, :prefix_nal_unit, :subset_sps]
  @primary_slice_types [:non_idr, :part_a, :idr]
  # NAL units that may follow the primary coded picture in the same access unit
  @nalu_types_after_primary [
    :non_idr,
    :part_a,
    :part_b,
    :part_c,
    :idr,
    :filler_data,
    :auxiliary_non_part,
    :extension
  ]

  @parse_errors [MatchError, FunctionClauseError, CaseClauseError, ArgumentError]

  @doc """
  Creates a new access unit splitter.
  """
  @spec new() :: t()
  def new(), do: %__MODULE__{}

  @doc """
  Processes a NAL unit.
  """
  @spec process(nalu :: binary(), t()) :: {access_unit() | nil, t()}
  def process(nalu_data, splitter) do
    case parse_nalu(nalu_data, splitter) do
      {:ok, {nalu, splitter}} ->
        do_process(nalu_data, nalu, splitter)

      :error ->
        Logger.warning("[AccessUnitSplitter] Ignore invalid nal unit")
        {nil, splitter}
    end
  end

  @doc """
  Flushes the splitter.

  Returns the buffered access unit (or `nil` if no picture was buffered) and a splitter
  ready to process a new stream. Parsed parameter sets are kept.
  """
  @spec flush(t()) :: {access_unit() | nil, t()}
  def flush(%{stage: :first} = splitter), do: {nil, reset(splitter)}

  def flush(splitter) do
    access_unit = Enum.reverse(splitter.access_unit)

    access_unit =
      if splitter.pending_prefix, do: access_unit ++ [splitter.pending_prefix], else: access_unit

    {access_unit, reset(splitter)}
  end

  defp do_process(nalu_data, nalu, %{stage: :first} = splitter) do
    cond do
      primary_slice?(nalu) ->
        {nil,
         %{
           splitter
           | stage: :second,
             access_unit: [nalu_data | splitter.access_unit],
             previous_nalu: nalu
         }}

      au_beginning?(nalu_data, nalu) or nalu.type == :sps_extension ->
        {nil, %{splitter | access_unit: [nalu_data | splitter.access_unit]}}

      true ->
        Logger.warning("[AccessUnitSplitter]: Invalid transition, ignore nal unit")
        {nil, splitter}
    end
  end

  defp do_process(nalu_data, nalu, %{stage: :end_of_seq} = splitter) do
    access_unit = Enum.reverse(splitter.access_unit)

    if nalu.type == :end_of_stream do
      {access_unit ++ [nalu_data], reset(splitter)}
    else
      {nil, splitter} = do_process(nalu_data, nalu, reset(splitter))
      {access_unit, splitter}
    end
  end

  defp do_process(nalu_data, nalu, %{stage: :second, pending_prefix: prefix} = splitter)
       when is_binary(prefix) do
    splitter = %{splitter | pending_prefix: nil}

    if NALU.vcl?(nalu) and not new_primary_coded_picture?(nalu, splitter.previous_nalu) do
      {nil, %{splitter | access_unit: [nalu_data, prefix | splitter.access_unit]}}
    else
      # The prefix NAL unit starts the next access unit
      access_unit = Enum.reverse(splitter.access_unit)
      splitter = %{splitter | stage: :first, access_unit: [prefix]}
      {nil, splitter} = do_process(nalu_data, nalu, splitter)
      {access_unit, splitter}
    end
  end

  defp do_process(nalu_data, nalu, %{stage: :second} = splitter) do
    cond do
      nalu.type == :end_of_stream ->
        {Enum.reverse([nalu_data | splitter.access_unit]), reset(splitter)}

      nalu.type == :end_of_seq ->
        {nil, %{splitter | stage: :end_of_seq, access_unit: [nalu_data | splitter.access_unit]}}

      # A prefix NAL unit may precede another slice of the same picture,
      # wait for the next NAL unit to decide.
      nalu.type == :prefix_nal_unit ->
        {nil, %{splitter | pending_prefix: nalu_data}}

      au_beginning?(nalu_data, nalu) ->
        access_unit = Enum.reverse(splitter.access_unit)
        {access_unit, %{splitter | stage: :first, access_unit: [nalu_data]}}

      new_primary_coded_picture?(nalu, splitter.previous_nalu) ->
        access_unit = Enum.reverse(splitter.access_unit)
        {access_unit, %{splitter | previous_nalu: nalu, access_unit: [nalu_data]}}

      nalu.type in @nalu_types_after_primary or raw_type(nalu_data) in 21..23 ->
        {nil, %{splitter | access_unit: [nalu_data | splitter.access_unit]}}

      true ->
        Logger.warning("[AccessUnitSplitter]: Invalid transition, ignore nal unit")
        {nil, splitter}
    end
  end

  defp reset(splitter) do
    %{splitter | stage: :first, access_unit: [], previous_nalu: nil, pending_prefix: nil}
  end

  defp au_beginning?(nalu_data, nalu) do
    nalu.type in @nalu_types_at_au_beginning or raw_type(nalu_data) in 16..18
  end

  defp raw_type(<<_::3, type::5, _rest::binary>>), do: type

  defp parse_nalu(nalu_data, splitter) do
    do_parse_nalu(nalu_data, splitter)
  rescue
    error in @parse_errors ->
      Logger.debug("[AccessUnitSplitter] Failed to parse nal unit: #{Exception.message(error)}")
      :error
  end

  defp do_parse_nalu(nalu_data, splitter) do
    case NALU.type(nalu_data) do
      :pps ->
        pps = NALU.parse(nalu_data)
        splitter = %{splitter | pps: Map.put(splitter.pps, pps.content.pic_parameter_set_id, pps)}
        {:ok, {pps, splitter}}

      :sps ->
        id = SPS.id(nalu_data)

        case splitter.sps do
          %{^id => {^nalu_data, sps}} ->
            {:ok, {sps, splitter}}

          _other ->
            sps = NALU.parse(nalu_data)
            splitter = %{splitter | sps: Map.put(splitter.sps, id, {nalu_data, sps})}
            {:ok, {sps, splitter}}
        end

      _other ->
        pps = fn pps_id ->
          pps = splitter.pps[pps_id]
          pps && pps.content
        end

        sps = fn pps_id ->
          with %{content: pps} <- splitter.pps[pps_id],
               {_data, %{content: sps}} <- splitter.sps[pps.seq_parameter_set_id] do
            sps
          else
            _other -> nil
          end
        end

        nalu = NALU.parse(nalu_data, sps: sps, pps: pps)

        if nalu.type in @primary_slice_types and is_nil(nalu.content.frame_num),
          do: :error,
          else: {:ok, {nalu, splitter}}
    end
  end

  # Partitions B and C and redundant slices never start a primary coded picture
  defp primary_slice?(%{type: type, content: content}) when type in @primary_slice_types,
    do: content.redundant_pic_cnt == 0

  defp primary_slice?(_nalu), do: false

  defp new_primary_coded_picture?(nalu, previous_nalu) do
    cond do
      not primary_slice?(nalu) -> false
      is_nil(previous_nalu) -> true
      true -> first_vcl_nalu_of_primary_picture?(nalu, previous_nalu)
    end
  end

  # Not part of 7.4.1.2.4. Disabled for separate colour planes,
  # where each plane has its own slice starting at macroblock 0.
  defguardp first_mb_in_slice_zero(a)
            when a.content.first_mb_in_slice == 0 and is_nil(a.content.colour_plane_id)

  defguardp frame_num_differs(a, b) when a.frame_num != b.frame_num

  defguardp pic_parameter_set_id_differs(a, b)
            when a.pic_parameter_set_id != b.pic_parameter_set_id

  defguardp field_pic_flag_differs(a, b) when a.field_pic_flag != b.field_pic_flag

  defguardp bottom_field_flag_differs(a, b) when a.bottom_field_flag != b.bottom_field_flag

  defguardp nal_ref_idc_differs_one_zero(a, b)
            when (a.nal_ref_idc == 0 or b.nal_ref_idc == 0) and
                   a.nal_ref_idc != b.nal_ref_idc

  # Fields default to 0 when the pic_order_cnt_type doesn't use them.
  defguardp pic_order_cnt_differs(a, b)
            when a.pic_order_cnt_lsb != b.pic_order_cnt_lsb or
                   a.delta_pic_order_cnt_bottom != b.delta_pic_order_cnt_bottom or
                   a.delta_pic_order_cnt != b.delta_pic_order_cnt

  defguardp idr_and_non_idr(a, b) when (a.type == :idr or b.type == :idr) and a.type != b.type

  defguardp idrs_with_idr_pic_id_differ(a, b)
            when a.type == :idr and b.type == :idr and
                   a.content.idr_pic_id != b.content.idr_pic_id

  # Conditions based on 7.4.1.2.4 "Detection of the first VCL NAL unit of a primary coded picture"
  # of the "ITU-T Rec. H.264 (01/2012)"
  defp first_vcl_nalu_of_primary_picture?(
         %{content: nalu_content} = nalu,
         %{content: last_nalu_content} = last_nalu
       )
       when first_mb_in_slice_zero(nalu)
       when frame_num_differs(nalu_content, last_nalu_content)
       when pic_parameter_set_id_differs(nalu_content, last_nalu_content)
       when field_pic_flag_differs(nalu_content, last_nalu_content)
       when bottom_field_flag_differs(nalu_content, last_nalu_content)
       when nal_ref_idc_differs_one_zero(nalu, last_nalu)
       when pic_order_cnt_differs(nalu_content, last_nalu_content)
       when idr_and_non_idr(nalu, last_nalu)
       when idrs_with_idr_pic_id_differ(nalu, last_nalu) do
    true
  end

  defp first_vcl_nalu_of_primary_picture?(_nalu, _last_nalu) do
    false
  end
end
