# Catalog import: seed file format

`catalog-import` adds brands and products to the shared catalog from two files in
one directory. How to run it against a live stack, backup first, is in
[DEPLOY.md §7e](../DEPLOY.md#7e-importing-catalog-seed-files). This page describes the
files.

The hosted instance's catalog comes from label-approval records in the TTB Public COLA
Registry, a public federal record. Those files are not part of this repository.
Self-hosters can import their own files in the format below.

## Files

| File | One row per |
|---|---|
| `seed-brands.tsv` | brand |
| `seed-products.tsv` | product of a brand in `seed-brands.tsv` |

Both files must be present, even if one of them has only its header row.

- **Encoding:** UTF-8. A byte order mark at the start is accepted. Any byte
  sequence that is not UTF-8 stops the import, naming the file and line.
- **Layout:** tab-separated. The first line is a header that names the columns.
  Columns can come in any order, and columns not listed below are ignored. A
  column named twice is an error.
- **No quoting:** a field is the text between two tabs, exactly as it is. A name
  can contain quote characters as they are. A field cannot contain a tab or a
  line break.
- **Line ends:** LF or CRLF. The last line does not need a line end.
- Every line must have exactly as many fields as the header. A line that does
  not stops the import, naming the file and line. A blank line is a line
  with one empty field.

## `seed-brands.tsv`

| Column | Required | Meaning |
|---|---|---|
| `display_name` | yes | The brand's name as people see it. Leading, trailing and repeated spaces are collapsed |
| `country` | no | Country of the brand, at most 100 characters. Empty means none |

## `seed-products.tsv`

| Column | Required | Meaning |
|---|---|---|
| `brand_display_name` | yes | The brand this product belongs to. It must match a `display_name` in `seed-brands.tsv`, exactly, after spaces are collapsed |
| `product_display_name` | yes | The product's name as people see it |
| `type` | yes | One of the app's drink types, written as the code: `WHISKEY`, `BOURBON`, `SCOTCH`, `RYE`, `VODKA`, `GIN`, `RUM`, `TEQUILA`, `BRANDY`, `COGNAC`, `WINE`, `WINE_RED`, `WINE_WHITE`, `WINE_ROSE`, `WINE_SPARKLING`, `WINE_DESSERT`, `BEER`, `IPA`, `STOUT`, `LAGER`, `PILSNER`, `WHEAT_BEER`, `CIDER`, `MEAD`, `LIQUEUR`, `AMARO`, `VERMOUTH`, `ABSINTHE`, `MEZCAL`, `SAKE`, `OTHER` |
| `subtype` | no | A finer style, at most 100 characters. Empty means none |

Barcode, size, ABV, description and image are never imported.

## How rows are matched

Every name gets a matching key from the app's own normalizer, the same one that
checks for duplicates when a user adds a brand or product. The key ignores case,
accents, punctuation and repeated spacing, so `Côte  Example` and `cote example`
have the same key. A single space still counts: `Foo Bar` and `FooBar` are
different keys, while `Foo-Bar` (punctuation removed) matches `FooBar`. Any key
that a file's producer computed is ignored.

- **A brand** is inserted only if no brand in the shared catalog has its key.
  If one does, the existing brand stays as it is.
- **A product** is inserted only if its brand has no shared product with its
  key. The brand is the shared row with the key of the `brand_display_name`'s
  row, so a seeded product can attach to a brand that was already there.
- **Users' private entries do not count.** A brand or product a user added and
  the maintainer has not yet approved is private to that user. The import does
  not see it: it neither blocks a seed row of the same name nor receives the
  seed's products. The two rows then exist side by side until the review merges
  them.
- **The same key twice in one file:** the first row wins. Later rows are counted
  as `same key as an earlier row` and each one is listed in the output, so you
  can see which names the normalizer treats as one.
- Imported rows are approved, shared catalog rows, visible to every user. They
  are not marked as created by a user.

## Rows that are dropped

A row that breaks one of the catalog's limits is dropped. The output counts
each reason and lists each dropped line. Dropped rows do not stop the import.

| Reason | Applies to | When |
|---|---|---|
| `name_empty` | brand, product | The name has no letter or digit |
| `name_too_long` | brand, product | The name, or its key, is over 255 characters |
| `country_too_long` | brand | `country` is over 100 characters |
| `unknown_type` | product | `type` is not one of the codes above |
| `subtype_too_long` | product | `subtype` is over 100 characters |
| `brand_not_in_file` | product | No row of `seed-brands.tsv` has its `brand_display_name` |
| `brand_dropped` | product | Its brand's row was dropped, and no other catalog brand has that brand's key (an empty key never matches) |

## Run and result

The import first checks that the database schema is at exactly the image's
migrations. It reads and checks both files in full before it writes anything.
It inserts every row in one transaction, so it either imports everything or
nothing. Running it again with the same files inserts nothing.

The output ends with one line per file and the elapsed time:

```
brands: read N, inserted N, already present N, same key as an earlier row N, dropped N (reason N, ...)
products: read N, inserted N, already present N, same key as an earlier row N, dropped N (reason N, ...)
elapsed: N ms
```

For each file, inserted + already present + same key + dropped = read.

| Exit code | Meaning |
|---|---|
| 0 | Imported (possibly 0 rows) |
| 1 | Nothing imported: a file is missing or malformed, the database refused the insert and everything was rolled back, or the command could not start against the database (`Could not start:`) |
| 2 | Usage: give exactly one directory |
| 3 | Refused: the database is behind or ahead of this image's migrations |
