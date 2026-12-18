defmodule Hako.JSON do
  @moduledoc false

  @spec encode!(term()) :: iodata()
  def encode!(value) do
    [encode_value(value, 0), "\n"]
  end

  defp encode_value(nil, _indent), do: "null"
  defp encode_value(true, _indent), do: "true"
  defp encode_value(false, _indent), do: "false"
  defp encode_value(int, _indent) when is_integer(int), do: Integer.to_string(int)
  defp encode_value(str, _indent) when is_binary(str), do: encode_string(str)

  defp encode_value([], _indent), do: "[]"

  defp encode_value(list, indent) when is_list(list) do
    next_indent = indent + 2
    pad = String.duplicate(" ", next_indent)
    close_pad = String.duplicate(" ", indent)

    items =
      list
      |> Enum.map(fn item -> [pad, encode_value(item, next_indent)] end)
      |> Enum.intersperse(",\n")

    ["[\n", items, "\n", close_pad, "]"]
  end

  defp encode_value(map, _indent) when is_map(map) and map_size(map) == 0, do: "{}"

  defp encode_value(map, indent) when is_map(map) do
    next_indent = indent + 2
    pad = String.duplicate(" ", next_indent)
    close_pad = String.duplicate(" ", indent)

    entries =
      map
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(fn {k, _v} -> k end)
      |> Enum.map(fn {k, v} ->
        [pad, encode_string(k), ": ", encode_value(v, next_indent)]
      end)
      |> Enum.intersperse(",\n")

    ["{\n", entries, "\n", close_pad, "}"]
  end

  defp encode_string(str) do
    [?", escape_string(str), ?"]
  end

  defp escape_string(<<>>), do: []
  defp escape_string(<<?", rest::binary>>), do: [~S(\") | escape_string(rest)]
  defp escape_string(<<?\\, rest::binary>>), do: [~S(\\) | escape_string(rest)]
  defp escape_string(<<?\b, rest::binary>>), do: [~S(\b) | escape_string(rest)]
  defp escape_string(<<?\f, rest::binary>>), do: [~S(\f) | escape_string(rest)]
  defp escape_string(<<?\n, rest::binary>>), do: [~S(\n) | escape_string(rest)]
  defp escape_string(<<?\r, rest::binary>>), do: [~S(\r) | escape_string(rest)]
  defp escape_string(<<?\t, rest::binary>>), do: [~S(\t) | escape_string(rest)]

  defp escape_string(<<c, rest::binary>>) when c < 0x20 do
    hex = c |> Integer.to_string(16) |> String.pad_leading(4, "0")
    ["\\u", hex | escape_string(rest)]
  end

  defp escape_string(<<c::utf8, rest::binary>>) do
    [<<c::utf8>> | escape_string(rest)]
  end
end
