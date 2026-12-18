defmodule Tmex.Format do
  @moduledoc """
  `-F` formats with random per-request record markers.

  Fields are joined by one random marker and each record ends with another,
  so values containing spaces, tabs or newlines cannot shift fields, and a
  short or truncated listing is detected instead of being read as fewer
  records.
  """

  @enforce_keys [:fields, :format, :sep, :term]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          fields: [String.t()],
          format: String.t(),
          sep: String.t(),
          term: String.t()
        }

  @field ~r/\A@?[a-z_]+\z/

  @doc "Build a format for the given tmux format variable names."
  @spec new([String.t()]) :: t()
  def new([_ | _] = fields) do
    Enum.each(fields, fn f ->
      Regex.match?(@field, f) || raise ArgumentError, "bad format field: #{inspect(f)}"
    end)

    sep = marker("F")
    term = marker("R")
    format = Enum.map_join(fields, sep, &"\#{#{&1}}") <> term
    %__MODULE__{fields: fields, format: format, sep: sep, term: term}
  end

  @doc """
  Parse output into a list of maps, one per record.

  The output must be zero or more complete records, each followed by an
  optional newline, and nothing else. Anything else is
  `{:error, {:malformed, output}}`.
  """
  @spec parse(t(), binary()) :: {:ok, [map()]} | {:error, {:malformed, binary()}}
  def parse(%__MODULE__{} = f, output) do
    {chunks, rest} = split_records(output, f.term, [])

    if rest == "" do
      parse_chunks(f, chunks, output)
    else
      {:error, {:malformed, output}}
    end
  end

  defp parse_chunks(f, chunks, output) do
    chunks
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, acc} ->
      values = String.split(chunk, f.sep)

      if length(values) == length(f.fields),
        do: {:cont, {:ok, [Map.new(Enum.zip(f.fields, values)) | acc]}},
        else: {:halt, {:error, {:malformed, output}}}
    end)
    |> case do
      {:ok, recs} -> {:ok, Enum.reverse(recs)}
      e -> e
    end
  end

  @doc "Parse output that must hold exactly one record."
  @spec parse_one(t(), binary()) :: {:ok, map()} | {:error, {:malformed, binary()}}
  def parse_one(f, output) do
    case parse(f, output) do
      {:ok, [rec]} -> {:ok, rec}
      {:ok, _} -> {:error, {:malformed, output}}
      e -> e
    end
  end

  defp split_records(output, term, acc) do
    case :binary.split(output, term) do
      [chunk, rest] ->
        chunk =
          case chunk do
            "\n" <> c -> c
            c -> c
          end

        split_records(rest, term, [chunk | acc])

      [rest] ->
        {Enum.reverse(acc), String.trim(rest, "\n")}
    end
  end

  @doc false
  def marker(kind) do
    "Tx" <> kind <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
  end
end
