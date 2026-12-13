defmodule Html2Markdown.TableConverter do
  @moduledoc """
  Handles conversion of HTML tables to Markdown format.

  Converts HTML tables to GitHub Flavored Markdown tables with support for:
  - Header detection (from `<th>` elements or `<thead>`)
  - Complex table structures with `<thead>` and `<tbody>`
  - Colspan handling (content repeated across columns)
  - Empty cells and malformed tables

  ## Examples

      # Simple table
      <table>
        <tr><th>Name</th><th>Age</th></tr>
        <tr><td>Alice</td><td>30</td></tr>
      </table>

      # Converts to:
      | Name | Age |
      | --- | --- |
      | Alice | 30 |

  ## Implementation Notes

  - Tables without headers still generate valid Markdown tables
  - Empty cells are preserved as empty columns
  - Malformed HTML is handled gracefully
  """

  alias Html2Markdown.{Converter, Options}

  # The HTML spec caps colspan at 1000.
  @max_colspan 1000

  @spec process_table(list(Floki.html_node()), Options.t()) :: String.t()
  def process_table(children, opts) do
    table =
      children
      |> extract_rows()
      |> process_table_rows(opts)

    "\n" <> table <> "\n"
  end

  # Rows can sit inside <thead>, <tbody> and <tfoot> or directly under <table>, and browsers
  # render all of them in document order, so every section is flattened in place. Floki does not
  # insert an implicit <tbody>, so `<thead>...</thead><tr>...</tr>` is common in parsed HTML.
  defp extract_rows(children) do
    children
    |> Enum.flat_map(fn
      {section, _, rows} when section in ["thead", "tbody", "tfoot"] -> rows
      other -> [other]
    end)
    |> wrap_stray_cells()
    |> Enum.filter(&match?({"tr", _, _}, &1))
  end

  # Generated HTML (e.g. newsletters) sometimes puts <td>/<th> straight into a section without a
  # <tr>. Browsers render those cells as a row, so consecutive stray cells are wrapped in one.
  defp wrap_stray_cells(nodes) do
    nodes
    |> Enum.chunk_by(&cell?/1)
    |> Enum.flat_map(fn [first | _] = chunk ->
      if cell?(first), do: [{"tr", [], chunk}], else: chunk
    end)
  end

  defp cell?({tag, _, _}), do: tag in ["td", "th"]
  defp cell?(_node), do: false

  defp process_table_rows(rows, opts) do
    # Get the number of columns from the first row
    column_count =
      case List.first(rows) do
        {"tr", _, cells} when is_list(cells) -> row_width(cells)
        # default column count
        _ -> 3
      end

    # Check if first row has only th elements (indicating it's a header row)
    is_header_row =
      case List.first(rows) do
        {"tr", _, cells} when is_list(cells) ->
          Enum.all?(cells, fn
            {"th", _, _} -> true
            _ -> false
          end)

        _ ->
          false
      end

    rows
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {row, index} ->
      row_str = process_table_row(row, column_count, opts)

      if index == 0 && is_header_row do
        row_str <> "\n" <> header_separator(row)
      else
        row_str
      end
    end)
  end

  defp process_table_row({"tr", _attrs, [_ | _] = cells}, column_count, opts) do
    case List.first(cells) do
      nil ->
        "|  |"

      {_, _, _} ->
        cell_contents = Enum.flat_map(cells, &expand_cell(&1, opts))

        # Add empty cells if needed to match column count
        empty_cells = List.duplicate("", max(column_count - length(cell_contents), 0))

        "| " <> Enum.join(cell_contents ++ empty_cells, " | ") <> " |"

      _ ->
        # Handle non-standard cell format (e.g., plain text)
        "| " <> Enum.map_join(cells, " | ", &process_cell(&1, opts)) <> " |"
    end
  end

  defp process_table_row({"tr", _attrs, []}, _column_count, _opts), do: "|  |"
  defp process_table_row({"tr", _attrs, nil}, _column_count, _opts), do: "|  |"
  defp process_table_row(_, _, _), do: ""

  # Helper function to handle various cell formats
  defp process_cell({_, _, content}, opts), do: Converter.process_children(content, opts)
  defp process_cell(text, _opts) when is_binary(text), do: String.trim(text)
  defp process_cell(_, _), do: ""

  defp process_table_cell({_, attrs, content}, opts) do
    cell_content = Converter.process_children(content, opts)
    indent = get_indent(attrs)
    String.duplicate("&ensp;", indent) <> cell_content
  end

  defp process_table_cell(_, _), do: ""

  # A spanning cell repeats its content once per spanned column so the row lines up with the
  # header. A cell holding a nested table is written once and padded with empty cells instead,
  # since repeating it would multiply the output at every level of nesting.
  defp expand_cell({_, attrs, children} = cell, opts) do
    content = process_table_cell(cell, opts)
    span = get_colspan(attrs)

    if span > 1 and contains_table?(children) do
      [content | List.duplicate("", span - 1)]
    else
      List.duplicate(content, span)
    end
  end

  defp expand_cell(other, opts), do: [process_table_cell(other, opts)]

  defp contains_table?(nodes) when is_list(nodes) do
    Enum.any?(nodes, fn
      {"table", _, _} -> true
      {_, _, children} -> contains_table?(children)
      _ -> false
    end)
  end

  defp contains_table?(_), do: false

  # Number of columns a row occupies, counting each cell's colspan.
  defp row_width(cells) do
    Enum.reduce(cells, 0, fn
      {_, attrs, _}, acc -> acc + get_colspan(attrs)
      _, acc -> acc + 1
    end)
  end

  # Parses colspan the way browsers do: leading digits are used ("2 " and "3px" are valid), and
  # anything that is not a positive integer ("", "abc", "0") counts as one column.
  defp get_colspan(attrs) do
    with {"colspan", value} <- List.keyfind(attrs, "colspan", 0),
         {n, _rest} when n > 0 <- Integer.parse(String.trim(value)) do
      min(n, @max_colspan)
    else
      _ -> 1
    end
  end

  defp get_indent(attrs) do
    case Enum.find(attrs, fn {attr, _} -> attr == "style" end) do
      {"style", style} ->
        case Regex.run(~r/padding-left:(\d+\.\d+)em;/, style) do
          [_, indent] ->
            indent |> String.to_float() |> ceil()

          _ ->
            0
        end

      _ ->
        0
    end
  end

  defp header_separator({"thead", _, [{"tr", _, cells}]}), do: header_separator({"tr", [], cells})

  # One separator per column the header row spans, so it matches the row above it.
  defp header_separator({"tr", _, cells}) when is_list(cells) do
    "| " <> Enum.map_join(1..max(row_width(cells), 1), " | ", fn _ -> "---" end) <> " |"
  end

  defp header_separator(_), do: "| --- |"
end
