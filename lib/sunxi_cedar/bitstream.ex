defmodule SunxiCedar.BitStream do
  @moduledoc """
  Pure-Elixir video bitstream framing helpers for H.264/HEVC Annex-B byte streams,
  MJPEG frames, and IVF (VP8/VP9) containers.
  """

  import Bitwise

  @max_units 100_000
  @max_ivf_frame_bytes 32 * 1024 * 1024
  @max_ivf_dim 8192

  @type ivf_frame :: %{pts: non_neg_integer(), data: binary()}
  @type ivf_stream :: %{
          codec: :vp8 | :vp9,
          width: pos_integer(),
          height: pos_integer(),
          fps_num: non_neg_integer(),
          fps_den: non_neg_integer(),
          frames: [ivf_frame()]
        }

  @doc """
  Splits an H.264 or H.265 Annex-B byte stream on 3-byte (`<<0, 0, 1>>`) and
  4-byte (`<<0, 0, 0, 1>>`) start codes, preserving each NAL unit's start code.
  """
  @spec split_annex_b(binary()) :: [binary()]
  def split_annex_b(data) when is_binary(data) do
    starts = find_start_codes(data)
    slice_from_starts(data, starts)
  end

  @doc """
  Groups Annex-B NAL units into frame-level access units suitable for CedarX's
  frame-package decoder mode.

  Parameter sets (`VPS`, `SPS`, `PPS`), `AUD`, and `SEI` units are prepended to
  the following VCL slice so every emitted access unit is self-contained.
  """
  @spec split_access_units(binary(), :h264 | :hevc | :h265) :: [binary()]
  def split_access_units(data, codec)
      when is_binary(data) and codec in [:h264, :hevc, :h265] do
    normalized = if codec == :h265, do: :hevc, else: codec
    nalus = split_annex_b(data)

    {completed, cur_acc, has_vcl} =
      Enum.reduce(nalus, {[], [], false}, fn nalu, {done, acc, has_vcl} ->
        kind = classify_nalu(nalu, normalized)

        cond do
          kind == :aud and acc != [] ->
            {[IO.iodata_to_binary(Enum.reverse(acc)) | done], [nalu], false}

          kind == :header and has_vcl ->
            {[IO.iodata_to_binary(Enum.reverse(acc)) | done], [nalu], false}

          kind == :vcl_first and has_vcl ->
            {[IO.iodata_to_binary(Enum.reverse(acc)) | done], [nalu], true}

          kind in [:vcl_first, :vcl_cont] ->
            {done, [nalu | acc], true}

          true ->
            {done, [nalu | acc], has_vcl}
        end
      end)

    final =
      case {cur_acc, has_vcl, completed} do
        {[], _, _} ->
          completed

        {trailing, false, [prev | rest]} ->
          [prev <> IO.iodata_to_binary(Enum.reverse(trailing)) | rest]

        {acc, _, _} ->
          [IO.iodata_to_binary(Enum.reverse(acc)) | completed]
      end

    Enum.reverse(final)
  end

  @doc """
  Splits a single JPEG image or concatenated MJPEG stream into individual JPEG
  frames bounded by SOI (`0xFF 0xD8`) and EOI (`0xFF 0xD9`).

  Respects JPEG marker segment lengths and `0xFF 0x00` byte-stuffing in entropy
  data so embedded bytes inside metadata or scan payloads do not split frames.
  """
  @spec split_jpeg(binary()) :: {:ok, [binary()]} | {:error, :invalid_bitstream}
  def split_jpeg(data) when is_binary(data) do
    case do_split_jpeg(data, 0, 0, []) do
      {:ok, []} -> {:error, :invalid_bitstream}
      {:ok, frames} -> {:ok, Enum.reverse(frames)}
      {:error, _} = err -> err
    end
  end

  def split_jpeg(_), do: {:error, :invalid_bitstream}

  @doc """
  Parses an IVF container (VP8 or VP9) with strict header and frame-length bounds.
  """
  @spec parse_ivf(binary()) :: {:ok, ivf_stream()} | {:error, :invalid_bitstream}
  def parse_ivf(
        <<"DKIF", 0::little-unsigned-16, hdr_size::little-unsigned-16, fourcc::binary-size(4),
          width::little-unsigned-16, height::little-unsigned-16, tb_den::little-unsigned-32,
          tb_num::little-unsigned-32, _frame_count::little-unsigned-32,
          _unused::little-unsigned-32, _rest::binary>> = bin
      )
      when hdr_size >= 32 and hdr_size <= byte_size(bin) do
    with {:ok, codec} <- ivf_codec(fourcc),
         true <-
           (width >= 2 and width <= @max_ivf_dim and rem(width, 2) == 0 and
              height >= 2 and height <= @max_ivf_dim and rem(height, 2) == 0 and
              tb_num > 0) ||
             {:error, :invalid_bitstream},
         payload <- binary_part(bin, hdr_size, byte_size(bin) - hdr_size),
         {:ok, frames} <- parse_ivf_frames(payload, 0, []) do
      {:ok,
       %{
         codec: codec,
         width: width,
         height: height,
         fps_num: tb_den,
         fps_den: tb_num,
         frames: frames
       }}
    end
  end

  def parse_ivf(_), do: {:error, :invalid_bitstream}

  # Annex-B helpers

  defp find_start_codes(data) do
    len = byte_size(data)
    find_start_codes(data, 0, len, 0, [])
  end

  defp find_start_codes(_data, _pos, _len, count, acc) when count >= @max_units do
    Enum.reverse(acc)
  end

  defp find_start_codes(_data, pos, len, _count, acc) when pos + 3 > len do
    Enum.reverse(acc)
  end

  defp find_start_codes(data, pos, len, count, acc) do
    case :binary.match(data, <<0, 0, 1>>, scope: {pos, len - pos}) do
      :nomatch ->
        Enum.reverse(acc)

      {match_pos, 3} ->
        {start_pos, sc_len} =
          if match_pos > pos and :binary.at(data, match_pos - 1) == 0 do
            {match_pos - 1, 4}
          else
            {match_pos, 3}
          end

        find_start_codes(data, start_pos + sc_len, len, count + 1, [start_pos | acc])
    end
  end

  defp slice_from_starts(_data, []), do: []

  defp slice_from_starts(data, starts) do
    len = byte_size(data)
    do_slice_from_starts(data, starts, len, [])
  end

  defp do_slice_from_starts(data, [s], len, acc) do
    unit = binary_part(data, s, len - s)
    Enum.reverse([unit | acc])
  end

  defp do_slice_from_starts(data, [s1, s2 | rest], len, acc) do
    unit = binary_part(data, s1, s2 - s1)
    do_slice_from_starts(data, [s2 | rest], len, [unit | acc])
  end

  defp strip_start_code(<<0, 0, 0, 1, rest::binary>>), do: rest
  defp strip_start_code(<<0, 0, 1, rest::binary>>), do: rest
  defp strip_start_code(other), do: other

  defp classify_nalu(nalu, :h264) do
    case strip_start_code(nalu) do
      <<hdr::8, rest::binary>> ->
        nal_type = hdr &&& 0x1F

        cond do
          nal_type == 9 ->
            :aud

          nal_type in [6, 7, 8, 13, 14, 15] ->
            :header

          nal_type in 1..5 ->
            case rest do
              <<slice_byte::8, _::binary>> ->
                if (slice_byte &&& 0x80) != 0, do: :vcl_first, else: :vcl_cont

              <<>> ->
                :vcl_first
            end

          true ->
            :other
        end

      <<>> ->
        :other
    end
  end

  defp classify_nalu(nalu, :hevc) do
    case strip_start_code(nalu) do
      <<hdr0::8, _hdr1::8, rest::binary>> ->
        nal_type = hdr0 >>> 1 &&& 0x3F

        cond do
          nal_type == 35 ->
            :aud

          nal_type in [32, 33, 34, 39] ->
            :header

          nal_type <= 31 ->
            case rest do
              <<slice_byte::8, _::binary>> ->
                if (slice_byte &&& 0x80) != 0, do: :vcl_first, else: :vcl_cont

              <<>> ->
                :vcl_first
            end

          true ->
            :other
        end

      _ ->
        :other
    end
  end

  # JPEG framing helpers

  defp do_split_jpeg(_data, _pos, count, _acc) when count >= @max_units do
    {:error, :invalid_bitstream}
  end

  defp do_split_jpeg(data, pos, count, acc) do
    len = byte_size(data)

    if pos >= len do
      {:ok, acc}
    else
      case :binary.match(data, <<0xFF, 0xD8>>, scope: {pos, len - pos}) do
        :nomatch ->
          if acc == [], do: {:error, :invalid_bitstream}, else: {:ok, acc}

        {soi_pos, 2} ->
          case scan_jpeg_end(data, soi_pos + 2, len) do
            {:ok, eoi_end} ->
              frame = binary_part(data, soi_pos, eoi_end - soi_pos)
              do_split_jpeg(data, eoi_end, count + 1, [frame | acc])

            {:error, _} = err ->
              err
          end
      end
    end
  end

  defp scan_jpeg_end(_data, pos, len) when pos + 2 > len, do: {:error, :invalid_bitstream}

  defp scan_jpeg_end(data, pos, len) do
    b0 = :binary.at(data, pos)

    if b0 != 0xFF do
      {:error, :invalid_bitstream}
    else
      {marker, next_pos} = skip_ff_fill(data, pos + 1, len)

      cond do
        marker == nil ->
          {:error, :invalid_bitstream}

        marker == 0xD9 ->
          {:ok, next_pos}

        marker == 0xDA ->
          # SOS segment header followed by entropy-coded scan until unstuffed marker
          with {:ok, scan_start} <- skip_jpeg_segment(data, next_pos, len) do
            scan_jpeg_entropy(data, scan_start, len)
          end

        marker in 0xD0..0xD7 or marker == 0x01 or marker == 0xD8 ->
          scan_jpeg_end(data, next_pos, len)

        true ->
          with {:ok, seg_end} <- skip_jpeg_segment(data, next_pos, len) do
            scan_jpeg_end(data, seg_end, len)
          end
      end
    end
  end

  defp skip_ff_fill(_data, pos, len) when pos >= len, do: {nil, pos}

  defp skip_ff_fill(data, pos, len) do
    case :binary.at(data, pos) do
      0xFF -> skip_ff_fill(data, pos + 1, len)
      marker -> {marker, pos + 1}
    end
  end

  defp skip_jpeg_segment(_data, pos, len) when pos + 2 > len, do: {:error, :invalid_bitstream}

  defp skip_jpeg_segment(data, pos, len) do
    <<seg_len::unsigned-big-16>> = binary_part(data, pos, 2)

    if seg_len < 2 or pos + seg_len > len do
      {:error, :invalid_bitstream}
    else
      {:ok, pos + seg_len}
    end
  end

  defp scan_jpeg_entropy(_data, pos, len) when pos >= len, do: {:error, :invalid_bitstream}

  defp scan_jpeg_entropy(data, pos, len) do
    case :binary.match(data, <<0xFF>>, scope: {pos, len - pos}) do
      :nomatch ->
        {:error, :invalid_bitstream}

      {ff_pos, 1} ->
        {marker, next_pos} = skip_ff_fill(data, ff_pos + 1, len)

        cond do
          marker == nil ->
            {:error, :invalid_bitstream}

          marker == 0x00 or marker in 0xD0..0xD7 ->
            scan_jpeg_entropy(data, next_pos, len)

          marker == 0xD9 ->
            {:ok, next_pos}

          true ->
            scan_jpeg_end(data, ff_pos, len)
        end
    end
  end

  # IVF helpers

  defp ivf_codec("VP80"), do: {:ok, :vp8}
  defp ivf_codec("VP90"), do: {:ok, :vp9}
  defp ivf_codec(_), do: {:error, :invalid_bitstream}

  defp parse_ivf_frames(<<>>, _count, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_ivf_frames(_bin, count, _acc) when count >= @max_units do
    {:error, :invalid_bitstream}
  end

  defp parse_ivf_frames(
         <<frame_size::little-unsigned-32, pts::little-unsigned-64, rest::binary>>,
         count,
         acc
       )
       when frame_size > 0 and frame_size <= @max_ivf_frame_bytes and
              byte_size(rest) >= frame_size do
    <<frame_data::binary-size(^frame_size), tail::binary>> = rest
    parse_ivf_frames(tail, count + 1, [%{pts: pts, data: frame_data} | acc])
  end

  defp parse_ivf_frames(_, _, _), do: {:error, :invalid_bitstream}
end
