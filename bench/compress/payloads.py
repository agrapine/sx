#!/usr/bin/env python3
# Writes the benchmark payloads into the directory given as the argument.
# The JSON payloads have the shape of the HttpArena /json/{count} response.
import json, os, random, sys

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
rng = random.Random(4754)
CATEGORIES = ["electronics", "books", "clothing", "home", "garden", "toys", "sports", "food"]
TAGS = ["new", "sale", "popular", "limited", "eco", "premium", "bestseller", "gift"]
WORDS = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"]

def item(i):
    price = rng.randint(100, 99999)
    quantity = rng.randint(1, 500)
    return {
        "id": i,
        "name": "%s %s %d" % (rng.choice(WORDS).title(), rng.choice(WORDS), i),
        "category": rng.choice(CATEGORIES),
        "price": price,
        "quantity": quantity,
        "active": rng.random() < 0.7,
        "tags": rng.sample(TAGS, rng.randint(1, 3)),
        "rating": {"score": round(rng.uniform(1, 5), 1), "count": rng.randint(0, 9999)},
        "total": price * quantity,
    }

def body(size):
    items = []
    while True:
        items.append(item(len(items)))
        text = json.dumps({"count": len(items), "items": items}, separators=(",", ":"))
        if len(text) >= size:
            return text.encode()

for name, size in (("json-1k", 1024), ("json-4k", 4096), ("json-12k", 12288), ("json-32k", 32768), ("json-128k", 131072)):
    open(os.path.join(out, name), "wb").write(body(size))

# The HttpArena json-comp responses of 25, 40 and 50 items (about 4.2,
# 6.7 and 8.4 KiB): the shape of its dataset.json.
def arena(count):
    items = [item(i) for i in range(count)]
    return json.dumps({"items": items, "count": count}, separators=(",", ":")).encode()

for count in (25, 40, 50):
    open(os.path.join(out, "json-ha-%d" % count), "wb").write(arena(count))

rows = "".join(
    '<tr class="row"><td class="id">%d</td><td><a href="/items/%d">%s</a></td><td class="price">%d.%02d</td></tr>\n'
    % (i, i, rng.choice(WORDS), rng.randint(1, 999), rng.randint(0, 99)) for i in range(400))
html = ('<!DOCTYPE html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n<title>Catalog</title>\n'
        '<link rel="stylesheet" href="/static/site.css">\n</head>\n<body>\n<table class="catalog">\n'
        + rows + '</table>\n<script src="/static/app.js"></script>\n</body>\n</html>\n')
open(os.path.join(out, "html"), "wb").write(html.encode())

css = "".join(
    ".%s-%d {\n  margin: %dpx %dpx;\n  padding: %dpx;\n  color: #%06x;\n  display: flex;\n  font-family: system-ui, sans-serif;\n}\n"
    % (rng.choice(WORDS), i, rng.randint(0, 32), rng.randint(0, 32), rng.randint(0, 16), rng.randint(0, 0xffffff)) for i in range(500))
open(os.path.join(out, "css"), "wb").write(css.encode())

js = "".join(
    "function %s%d(items, options) {\n  const result = [];\n  for (let i = 0; i < items.length; i++) {\n"
    "    if (items[i].%s > %d) { result.push(items[i]); }\n  }\n  return options && options.sort ? result.sort() : result;\n}\n"
    % (rng.choice(WORDS), i, rng.choice(["price", "quantity", "score"]), rng.randint(0, 1000)) for i in range(400))
open(os.path.join(out, "js"), "wb").write(js.encode())

open(os.path.join(out, "binary"), "wb").write(bytes(rng.getrandbits(8) for _ in range(65536)))
