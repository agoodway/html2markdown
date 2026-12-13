defmodule Html2Markdown.Parser do
  @moduledoc """
  Handles HTML preprocessing and parsing operations.

  This module is responsible for:
  1. Parsing HTML content using Floki
  2. Filtering out non-content elements
  3. Preparing the document tree for conversion

  ## Filtering Strategy

  The parser removes elements in two ways:
  - **Tag-based filtering**: Removes elements like `<script>`, `<style>`, `<nav>`
  - **Class-based filtering**: Removes elements with navigation classes like "footer", "sidebar"

  ## Performance

  Uses MapSet for O(1) lookup performance when checking tags and classes.
  """

  alias Html2Markdown.Options

  @type html_tree :: list(Floki.html_node())

  @doc """
  Preprocesses HTML content by parsing it and filtering out non-content elements.
  """
  @spec preprocess_content(String.t(), Options.t()) :: html_tree()
  def preprocess_content(content, opts) do
    # Convert lists to MapSets for O(1) lookup performance
    non_content_tags_set = MapSet.new(opts.non_content_tags)
    navigation_classes_set = MapSet.new(opts.navigation_classes)

    content
    |> prep_document()
    |> Floki.parse_document!()
    |> extract_and_filter_body(non_content_tags_set, navigation_classes_set)
  end

  defp prep_document(content) do
    content = if is_html_document?(content), do: content, else: wrap_fragment(content)

    # Preserve whitespace in code blocks by replacing whitespace spans
    # with placeholders that won't be stripped by Floki
    content
    |> strip_conditional_markers()
    |> preserve_code_whitespace()
  end

  # Outlook and Word wrap fallback content in "downlevel-revealed" conditional comments, e.g.
  # `<![if !supportLists]>·<![endif]>` around list bullets. Floki keeps these markers as literal
  # text, so they are removed here. The content between them is kept, since that is what
  # browsers display. Ordinary `<!--[if ...]>...<![endif]-->` comments are untouched and are
  # dropped later as comments.
  defp strip_conditional_markers(content) do
    String.replace(content, ~r/<!\[(?:if\b[^\]]*|endif)\]>/i, "")
  end

  # Replace whitespace-only spans in code blocks with placeholders
  defp preserve_code_whitespace(content) do
    # Match <pre> or <code> blocks and preserve whitespace within them
    content
    |> String.replace(~r/<(pre|code)([^>]*)>(.*?)<\/\1>/s, fn full_match ->
      case Regex.run(~r/<(pre|code)([^>]*)>(.*?)<\/\1>/s, full_match) do
        [_, tag, attrs, inner] ->
          preserved_inner =
            inner
            |> String.replace(~r/<span([^>]*class="w"[^>]*)>([^<]*)<\/span>/, fn span_match ->
              case Regex.run(~r/<span([^>]*class="w"[^>]*)>([^<]*)<\/span>/, span_match) do
                [_, span_attrs, ws_content] ->
                  # Encode whitespace content to preserve it
                  encoded = Base.encode64(ws_content)
                  ~s(<span#{span_attrs} data-ws="#{encoded}"></span>)

                _ ->
                  span_match
              end
            end)

          "<#{tag}#{attrs}>#{preserved_inner}</#{tag}>"

        _ ->
          full_match
      end
    end)
  end

  defp is_html_document?(content) do
    content
    |> String.downcase()
    |> String.contains?(["<html", "<body", "<head"])
  end

  defp wrap_fragment(fragment), do: "<html><body>#{fragment}</body></html>"

  # Optimized: Single traversal for all filtering operations
  defp extract_and_filter_body(document, non_content_tags_set, navigation_classes_set) do
    # Find body tag and extract its children
    body_nodes = Floki.find(document, "body")

    nodes_to_filter =
      case body_nodes do
        [{"body", _, children}] -> children
        [] -> document
        other -> other
      end

    # Filter all nodes in a single pass
    filter_nodes(nodes_to_filter, non_content_tags_set, navigation_classes_set)
  end

  defp filter_children(children, non_content_tags_set, navigation_classes_set) do
    children
    |> Enum.map(&filter_node(&1, non_content_tags_set, navigation_classes_set))
    |> Enum.reject(&is_nil/1)
  end

  defp filter_nodes(nodes, non_content_tags_set, navigation_classes_set) when is_list(nodes) do
    nodes
    |> Enum.map(&filter_node(&1, non_content_tags_set, navigation_classes_set))
    |> Enum.reject(&is_nil/1)
  end

  defp filter_node({:comment, _}, _, _), do: nil

  defp filter_node({tag, attrs, children}, non_content_tags_set, navigation_classes_set)
       when is_binary(tag) do
    cond do
      # Check if it's a non-content tag
      MapSet.member?(non_content_tags_set, tag) ->
        nil

      # Check for navigation classes (except body)
      tag != "body" && has_nav_class?(attrs, navigation_classes_set) ->
        nil

      # Otherwise, filter children recursively
      true ->
        filtered_children =
          filter_children(children, non_content_tags_set, navigation_classes_set)

        {tag, attrs, filtered_children}
    end
  end

  defp filter_node(node, _, _), do: node

  # Optimized: Check if any navigation class is contained in the class string
  defp has_nav_class?(attrs, navigation_classes_set) do
    case List.keyfind(attrs, "class", 0) do
      {"class", class_string} ->
        # Check if any navigation class is a substring of the class string
        Enum.any?(navigation_classes_set, fn nav_class ->
          String.contains?(class_string, nav_class)
        end)

      _ ->
        false
    end
  end
end
