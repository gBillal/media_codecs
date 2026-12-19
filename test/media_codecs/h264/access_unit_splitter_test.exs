defmodule MediaCodecs.H264.AccessUnitSplitterTest do
  use ExUnit.Case, async: true

  alias ExUnit.CaptureLog
  alias MediaCodecs.H264.{AccessUnitSplitter, NaluSplitter}

  @test_files_names ["10-720a", "10-720p"]

  @au_lengths_snapshot %{
    "10-720a" => [779, 146, 94, 136],
    "10-720p" => [25_701, 19_044, 14_380, 14_282, 14_762, 18_703, 14_736, 13_603, 12_095, 17_229]
  }

  test "split nalus into access units" do
    for name <- @test_files_names do
      path = "test/fixtures/h264/#{name}.h264"

      access_units =
        path
        |> File.stream!(1024)
        |> Stream.transform(
          fn -> NaluSplitter.new() end,
          &NaluSplitter.process/2,
          &{NaluSplitter.flush(&1), &1},
          fn _acc -> :ok end
        )
        |> Stream.transform(
          fn -> AccessUnitSplitter.new() end,
          fn nalu, splitter ->
            case AccessUnitSplitter.process(nalu, splitter) do
              {nil, splitter} -> {[], splitter}
              {au, splitter} -> {[au], splitter}
            end
          end,
          fn splitter ->
            case AccessUnitSplitter.flush(splitter) do
              {nil, splitter} -> {[], splitter}
              {au, splitter} -> {[au], splitter}
            end
          end,
          fn _acc -> :ok end
        )
        |> Enum.to_list()

      access_units =
        Enum.map(access_units, fn au -> Enum.map_join(au, &<<1::32, &1::binary>>) end)

      assert length(access_units) == length(@au_lengths_snapshot[name])
      assert Enum.map(access_units, &byte_size/1) == @au_lengths_snapshot[name]
    end
  end

  test "ignore invalid nalus" do
    splitter = AccessUnitSplitter.new()

    logs =
      CaptureLog.capture_log(fn ->
        assert {nil, splitter} = AccessUnitSplitter.process(<<64, 1, 1>>, splitter)
        assert {nil, _splitter} = AccessUnitSplitter.process(<<70, 1, 16>>, splitter)
      end)

    assert logs =~ "Invalid transition, ignore nal unit"

    logs =
      CaptureLog.capture_log(fn ->
        assert {nil, splitter} = AccessUnitSplitter.process(<<0, 1, 225>>, splitter)
        assert {nil, _splitter} = AccessUnitSplitter.process(<<30, 1, 79>>, splitter)
      end)

    assert logs =~ "Invalid transition, ignore nal unit"
  end

  describe "crafted streams" do
    test "keeps every slice of a multi-slice picture as a binary" do
      sps = sps()
      pps = pps()
      idr_0 = slice(:idr, first_mb: 0)
      idr_1 = slice(:idr, first_mb: 10)
      p_0 = slice(:non_idr, first_mb: 0, frame_num: 1, poc_lsb: 2)

      {aus, splitter} = run([sps, pps, idr_0, idr_1, p_0])

      assert aus == [[sps, pps, idr_0, idr_1]]
      assert {[^p_0], _splitter} = AccessUnitSplitter.flush(splitter)
    end

    test "reparses an SPS that comes back after being replaced" do
      sps_a = sps(log2_max_frame_num_minus4: 0)
      sps_b = sps(log2_max_frame_num_minus4: 4)

      {_aus, splitter} = run([sps_a, sps_b, sps_a])

      assert %{0 => {^sps_a, %{content: %{log2_max_frame_num_minus4: 0}}}} = splitter.sps
    end

    test "keeps redundant slices in the primary picture access unit" do
      pps = pps(redundant_pic_cnt_present_flag: 1)
      primary = slice(:non_idr, first_mb: 0, redundant_pic_cnt: 0)
      redundant = slice(:non_idr, first_mb: 0, redundant_pic_cnt: 1)

      {aus, splitter} = run([sps(), pps, primary, redundant])

      assert aus == []
      assert {[_sps, ^pps, ^primary, ^redundant], _splitter} = AccessUnitSplitter.flush(splitter)
    end

    test "detects a new picture from delta_pic_order_cnt with pic_order_cnt_type 1" do
      sps = sps(pic_order_cnt_type: 1)
      pic_1 = slice(:non_idr, first_mb: 0, delta_pic_order_cnt: 0, sps: [pic_order_cnt_type: 1])
      pic_2 = slice(:non_idr, first_mb: 3, delta_pic_order_cnt: 2, sps: [pic_order_cnt_type: 1])

      assert {[[^sps, _pps, ^pic_1]], _splitter} = run([sps, pps(), pic_1, pic_2])
    end

    test "keeps slices of separate colour planes in one access unit" do
      sps = sps(profile_idc: 244, separate_colour_plane_flag: 1)
      planes = for id <- 0..2, do: slice(:idr, first_mb: 0, colour_plane_id: id)

      {aus, splitter} = run([sps, pps() | planes])

      assert aus == []
      assert {[^sps, _pps | ^planes], _splitter} = AccessUnitSplitter.flush(splitter)
    end

    test "data partitions B and C stay with their partition A" do
      part_a = slice(:part_a, first_mb: 0)
      part_b = <<0x63, 0x80>>
      part_c = <<0x64, 0x80>>
      next = slice(:part_a, first_mb: 0, frame_num: 1)

      assert {[[_sps, _pps, ^part_a, ^part_b, ^part_c]], _splitter} =
               run([sps(), pps(), part_a, part_b, part_c, next])
    end

    test "prefix NAL units only start an access unit before a new picture" do
      prefix = <<0x6E, 0x80>>
      slice_0 = slice(:idr, first_mb: 0)
      slice_1 = slice(:idr, first_mb: 10)
      next = slice(:non_idr, first_mb: 0, frame_num: 1)

      {aus, splitter} = run([sps(), pps(), prefix, slice_0, prefix, slice_1, prefix, next])

      assert [[_sps, _pps, ^prefix, ^slice_0, ^prefix, ^slice_1]] = aus
      assert {[^prefix, ^next], _splitter} = AccessUnitSplitter.flush(splitter)
    end

    test "subset SPS and reserved types 16..18 start a new access unit" do
      subset_sps = <<0x6F, 0x80>>
      reserved = <<0x70, 0x80>>
      idr = slice(:idr, first_mb: 0)

      assert {[[_sps, _pps, ^idr], [^subset_sps, _idr]], _splitter} =
               run([sps(), pps(), idr, subset_sps, idr, reserved])
    end

    test "end of stream completes the access unit" do
      idr = slice(:idr, first_mb: 0)
      end_of_seq = <<0x0A>>
      end_of_stream = <<0x0B>>

      assert {[[_sps, _pps, ^idr, ^end_of_seq, ^end_of_stream]], splitter} =
               run([sps(), pps(), idr, end_of_seq, end_of_stream])

      assert {nil, _splitter} = AccessUnitSplitter.flush(splitter)
    end

    test "end of sequence is followed by a new access unit" do
      idr = slice(:idr, first_mb: 0)
      end_of_seq = <<0x0A>>

      assert {[[_sps, _pps, ^idr, ^end_of_seq]], splitter} =
               run([sps(), pps(), idr, end_of_seq, idr])

      assert {[^idr], _splitter} = AccessUnitSplitter.flush(splitter)
    end

    test "flush resets the splitter but keeps parameter sets" do
      idr = slice(:idr, first_mb: 0)
      {[], splitter} = run([sps(), pps(), idr])

      assert {[_sps, _pps, ^idr], splitter} = AccessUnitSplitter.flush(splitter)
      assert {nil, splitter} = AccessUnitSplitter.flush(splitter)
      # Parameter sets are still known, so the slice can be parsed
      assert {nil, splitter} = AccessUnitSplitter.process(idr, splitter)
      assert {[^idr], _splitter} = AccessUnitSplitter.flush(splitter)
    end

    test "truncated nal units are ignored instead of crashing" do
      logs =
        CaptureLog.capture_log(fn ->
          assert {nil, splitter} =
                   AccessUnitSplitter.process(<<0x67, 0x42>>, AccessUnitSplitter.new())

          assert {nil, splitter} = AccessUnitSplitter.process(<<0x68>>, splitter)
          assert {nil, _splitter} = AccessUnitSplitter.process(<<>>, splitter)
        end)

      assert logs =~ "Ignore invalid nal unit"
    end
  end

  defp run(nalus) do
    Enum.flat_map_reduce(nalus, AccessUnitSplitter.new(), fn nalu, splitter ->
      case AccessUnitSplitter.process(nalu, splitter) do
        {nil, splitter} -> {[], splitter}
        {au, splitter} -> {[au], splitter}
      end
    end)
  end

  defp sps(opts \\ []) do
    profile_idc = Keyword.get(opts, :profile_idc, 66)
    poc_type = Keyword.get(opts, :pic_order_cnt_type, 0)

    chroma =
      if profile_idc == 244,
        do: [
          ue: 3,
          u1: Keyword.get(opts, :separate_colour_plane_flag, 0),
          ue: 0,
          ue: 0,
          u1: 0,
          u1: 0
        ],
        else: []

    poc =
      case poc_type do
        0 -> [ue: 0]
        # delta_pic_order_always_zero_flag, offsets, num_ref_frames_in_pic_order_cnt_cycle
        1 -> [u1: 0, se: 0, se: 0, ue: 0]
        2 -> []
      end

    rbsp(
      0x67,
      [u8: profile_idc, u8: 0, u8: 30, ue: 0] ++
        chroma ++
        [ue: Keyword.get(opts, :log2_max_frame_num_minus4, 0), ue: poc_type] ++
        poc ++
        [ue: 1, u1: 0, ue: 19, ue: 14, u1: 1, u1: 1, u1: 0, u1: 0]
    )
  end

  defp pps(opts \\ []) do
    rbsp(0x68,
      ue: 0,
      ue: 0,
      u1: 0,
      u1: Keyword.get(opts, :bottom_field_pic_order_in_frame_present_flag, 0),
      ue: 0,
      ue: 0,
      ue: 0,
      u1: 0,
      u2: 0,
      se: 0,
      se: 0,
      se: 0,
      u1: 0,
      u1: 0,
      u1: Keyword.get(opts, :redundant_pic_cnt_present_flag, 0)
    )
  end

  # Slice header matching sps/1 and pps/1 (log2_max_frame_num_minus4 = 0, frame_mbs_only_flag = 1)
  defp slice(type, opts) do
    sps_opts = Keyword.get(opts, :sps, [])

    {header, type_bits} =
      case type do
        :idr -> {0x65, [ue: 7]}
        :non_idr -> {0x41, [ue: 5]}
        :part_a -> {0x42, [ue: 5]}
      end

    colour_plane =
      if id = opts[:colour_plane_id], do: [u2: id], else: []

    idr_pic_id = if type == :idr, do: [ue: 0], else: []

    poc =
      case Keyword.get(sps_opts, :pic_order_cnt_type, 0) do
        0 -> [u4: Keyword.get(opts, :poc_lsb, 0)]
        1 -> [se: Keyword.get(opts, :delta_pic_order_cnt, 0)]
      end

    redundant =
      if cnt = opts[:redundant_pic_cnt], do: [ue: cnt], else: []

    rbsp(
      header,
      [ue: Keyword.fetch!(opts, :first_mb)] ++
        type_bits ++
        [ue: 0] ++
        colour_plane ++
        [u4: Keyword.get(opts, :frame_num, 0)] ++ idr_pic_id ++ poc ++ redundant ++ [u8: 0xFF]
    )
  end

  defp rbsp(header, fields) do
    body = for field <- fields, into: <<>>, do: encode(field)
    padding = rem(8 - rem(bit_size(body) + 1, 8), 8)
    <<header, body::bitstring, 1::1, 0::size(padding)>>
  end

  defp encode({:ue, value}) do
    size = value |> Kernel.+(1) |> Integer.digits(2) |> length()
    <<0::size(size - 1), value + 1::size(size)>>
  end

  defp encode({:se, value}), do: encode({:ue, if(value > 0, do: 2 * value - 1, else: -2 * value)})
  defp encode({:u1, value}), do: <<value::1>>
  defp encode({:u2, value}), do: <<value::2>>
  defp encode({:u4, value}), do: <<value::4>>
  defp encode({:u8, value}), do: <<value::8>>
end
