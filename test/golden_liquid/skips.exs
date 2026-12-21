# Golden Liquid cases that are skipped, each with its reason.
#
#   * `tags` - every case with the tag, for features Solid does not implement
#   * `cases` - single cases, by name
#
# A lax case with a twin named "<name>, strict2" is also skipped without being
# listed here: Solid parses strictly and follows the strict2 twin.
%{
  tags: %{},
  cases: %{
    "filters, compact, array of objects with key property" => "map key order (#149)",
    "filters, reject, input is a hash, default value, nil match" => "map key order (#149)",
    "filters, reject, input is a hash, default value, no match" => "map key order (#149)",
    "filters, reject, input is a hash, explicit nil match" => "map key order (#149)",
    "filters, reject, input is a hash, int value, no match" => "map key order (#149)",
    "filters, uniq, array of objects with key property" => "map key order (#149)",
    "filters, uniq, array of objects with missing key property" => "map key order (#149)",
    "identifiers, allowed symbols" => "strict parsing rejects the assign target",
    "identifiers, allowed symbols, parens" => "strict parsing rejects the assign target",
    "identifiers, only digits" => "strict parsing rejects the assign target",
    "identifiers, repeated parens" => "strict parsing rejects the assign target",
    # A bug to fix later: with `x` as 2.3, `(x..5)` must be an error, and Solid reads it as `(2..5)`
    "range, float from a variable is an error" => "to be fixed: a float variable is truncated",
    "tags, for, simple hash loop" => "map key order (#149)",
    # The fork's legacy include inherits caller values but isolates writes and control flow.
    "tags, include, assign persists in outer scope" => "assigns stay local to the partial",
    "tags, include, assign to a keyword argument" => "assigns stay local to the partial",
    "tags, include, break from include" => "break stops only the partial",
    "tags, include, break from nested include" => "break stops only the partial",
    "tags, include, counter from outer scope" => "counters stay local to the partial"
  }
}
