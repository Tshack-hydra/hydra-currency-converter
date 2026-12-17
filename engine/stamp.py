"""Add converted-currency amounts to a Hydra quote PDF.

Nothing already in the PDF is edited: new text is appended as an incremental
update, so the original bytes are kept intact at the start of the output file.
"""
import argparse
import json
import os
import re
import shutil
import sys
from decimal import Decimal, ROUND_HALF_UP

import pymupdf as fitz

SYMBOLS = {"GBP": "£", "USD": "$", "EUR": "€", "JPY": "¥", "CNY": "CN¥",
           "CAD": "CA$", "AUD": "A$", "HKD": "HK$", "SGD": "S$",
           "CHF": "CHF ", "AED": "AED ", "SAR": "SAR ", "DKK": "DKK ",
           "SEK": "SEK ", "NOK": "NOK "}

# MuPDF's built-in Helvetica faces are Nimbus Sans, the font Hydra quotes use.
FONTS = {False: ("HydraNimbus", fitz.Font("helv")),
         True: ("HydraNimbusBold", fitz.Font("hebo"))}

# Room between a converted amount and the original, for the "/" between them.
SLASH = 13

MONEY = re.compile(r"^(-)?\s*([£$€])?\s*(-)?(\d{1,3}(?:,\d{3})+|\d+)\.(\d{2})$")


def spans_of(page):
    out = []
    for block in page.get_text("dict")["blocks"]:
        for line in block.get("lines", []):
            for s in line["spans"]:
                if s["text"].strip():
                    out.append({
                        "text": s["text"].strip(),
                        "bbox": fitz.Rect(s["bbox"]),
                        "y": s["origin"][1],
                        "size": s["size"],
                        "bold": "Bold" in s["font"],
                        "color": fitz.sRGB_to_pdf(s["color"]),
                    })
    return out


def money(text):
    m = MONEY.match(text)
    if not m:
        return None
    value = Decimal(m.group(4).replace(",", "") + "." + m.group(5))
    return (-value if m.group(1) or m.group(3) else value), m.group(2)


def find_columns(all_spans):
    """Column positions from the black table header (Item ... Price ... Total)."""
    total_right = price_centre = None
    for spans in all_spans:
        for s in spans:
            if s["text"] == "Total" and s["bold"]:
                total_right = s["bbox"].x1
            if s["text"] == "Price" and s["bold"]:
                price_centre = (s["bbox"].x0 + s["bbox"].x1) / 2
    if total_right is None:
        raise ValueError("This doesn't look like a Hydra quote: no 'Total' "
                         "column heading was found. Scanned PDFs are not supported.")
    return total_right, price_centre


def fmt(value, code, grouped):
    value = value.quantize(Decimal("0.01"), ROUND_HALF_UP)
    sign = "-" if value < 0 else ""
    body = f"{abs(value):,.2f}" if grouped else f"{abs(value):.2f}"
    return sign + SYMBOLS.get(code, code + " ") + body


class PageWriter:
    def __init__(self, page, spans):
        self.page = page
        self.taken = [fitz.Rect(s["bbox"]) for s in spans]
        self.loaded = set()

    def box(self, text, x, y, size, bold):
        width = FONTS[bold][1].text_length(text, size)
        return fitz.Rect(x, y - size * 0.74, x + width, y + size * 0.2)

    def free(self, rect):
        if rect.x0 < 20 or rect.x1 > self.page.rect.x1 - 15 or rect.y1 > self.page.rect.y1 - 8:
            return False
        for other in self.taken:
            overlap = rect & other
            # Word boxes include generous line spacing, so allow a slight touch.
            if not overlap.is_empty and overlap.height > 2.6 and overlap.width > 0.5:
                return False
        return True

    def put(self, text, x, y, size, bold, color=(0, 0, 0)):
        name, font = FONTS[bold]
        if name not in self.loaded:
            self.page.insert_font(fontname=name, fontbuffer=font.buffer)
            self.loaded.add(name)
        self.page.insert_text((x, y), text, fontname=name, fontsize=size, color=color)
        self.taken.append(self.box(text, x, y, size, bold))

    def put_right(self, text, right, y, size, bold, color):
        x = right - FONTS[bold][1].text_length(text, size)
        if not self.free(self.box(text, x, y, size, bold)):
            return False
        self.put(text, x, y, size, bold, color)
        return True


def width(text, bold=False, size=9):
    return FONTS[bold][1].text_length(text, size)


def relayout(doc, all_spans, total_right, currency, rate, show, unit_price, warnings):
    """Make room for the converted amounts to sit beside the originals.

    Moves the Type, Quantity, Price and Discount columns and the "Total for"
    labels to the left. Moved text is rewritten in the same font, size and
    colour. Returns the right-hand edge for converted section and line totals.
    """
    heads = {}
    for spans in all_spans:
        for s in spans:
            if s["bold"] and s["text"] in ("Type", "Quantity", "Price", "Discount"):
                heads[s["text"]] = (s["bbox"].x0 + s["bbox"].x1) / 2
    lines, sections = [], []
    for spans in all_spans:
        for s in spans:
            parsed = money(s["text"])
            if parsed and abs(s["bbox"].x1 - total_right) < 3:
                if not s["bold"] and parsed[1] is None:
                    lines.append((s, parsed[0]))
                elif s["bold"] and parsed[1] and total_label(spans, s):
                    sections.append((s, parsed[0]))
    anchors = [s["bbox"].x0 for s, _ in sections] or [s["bbox"].x0 for s, _ in lines]
    if not anchors:
        return None
    edge = min(anchors) - SLASH

    # Which spans belong to which column: they are centred under the heading.
    def column(s):
        box = s["bbox"]
        if s["bold"] or box.x0 < 250:
            return None
        for name, centre in heads.items():
            if abs((box.x0 + box.x1) / 2 - centre) < 4:
                return name
        return None

    move = ("items" in show and lines) or unit_price
    centres, type_left = dict(heads), None
    if move and len(heads) == 4:
        wide = {name: width(name, True) for name in heads}
        unit_w = 0
        for spans in all_spans:
            for s in spans:
                name = column(s)
                if name:
                    wide[name] = max(wide[name], width(s["text"]))
                    if name == "Price" and unit_price and money(s["text"]):
                        value = money(s["text"])[0] * rate
                        unit_w = max(unit_w, width(fmt(value, currency, False)))
        usd_w = max([width(fmt(v * rate, currency, False)) for _, v in lines] or [0]) \
            if "items" in show else 0
        limit = edge - usd_w - 6 if usd_w else min(s["bbox"].x0 for s, _ in lines) - 8
        gap = 5
        right = limit
        for name in ("Discount", "Price", "Quantity", "Type"):
            centres[name] = min(heads[name], right - wide[name] / 2)
            right = centres[name] - wide[name] / 2 - gap
            if name == "Price" and unit_w:
                right -= unit_w + SLASH
        type_left = centres["Type"] - wide["Type"] / 2
        divider = limit + 3

    for index, (page, spans) in enumerate(zip(doc, all_spans)):
        redo, header = [], []  # (span, new x, new baseline, text)
        for s in spans:
            name = column(s)
            if name and abs(centres[name] - heads[name]) > 0.1:
                x = s["bbox"].x0 + centres[name] - heads[name]
                redo.append((s, x, s["y"], s["text"]))
            if s["bold"] and s["text"] in heads and type_left is not None:
                header.append(s)
        if "sections" in show:
            for s, value in sections:
                if s not in spans:
                    continue
                label = total_label(spans, s)
                new_right = edge - width(fmt(value * rate, currency, True), True) - 12
                if label["bbox"].x1 > new_right:
                    x = label["bbox"].x0 - (label["bbox"].x1 - new_right)
                    redo.append((label, x, label["y"], label["text"]))
        # Rewrap descriptions that would now run into the Type column.
        if type_left is not None:
            redo += rewrap(spans, column, type_left - 6, warnings, index)

        removed = [r[0] for r in redo] + header
        removed = list({id(s): s for s in removed}.values())
        for s in removed:
            box = s["bbox"]
            page.add_redact_annot(fitz.Rect(box.x0 + 0.5, s["y"] - 5, box.x1 - 0.5,
                                            s["y"] - 1), fill=False)
        if removed:
            page.apply_redactions(images=0, graphics=0)

        writer = PageWriter(page, [])
        if header:
            redraw_header(writer, header, heads, centres, divider,
                          unit_w if unit_price else 0)
        gone = {id(s) for s in removed}
        for s, x, y, text in redo:
            writer.put(text, x, y, s["size"], s["bold"], s["color"])
        for s, x, y, text in redo:
            if id(s) in gone:
                gone.discard(id(s))
                spans.remove(s)
            spans.append(dict(s, text=text, y=y, bbox=writer.box(text, x, y, s["size"], s["bold"])))
    return edge


def redraw_header(writer, header, heads, centres, divider, unit_w):
    page = writer.page
    y = header[0]["y"]
    fills = [d["rect"] for d in page.get_drawings()
             if d.get("fill") and max(d["fill"]) < 0.2 and d["rect"].y0 < y < d["rect"].y1]
    if not fills:
        return
    top, bottom = min(r.y0 for r in fills), max(r.y1 for r in fills)
    price_w = width("0000.00")
    order = ["Type", "Quantity", "Price", "Discount"]
    spot = dict(centres)
    if unit_w:
        spot["Price"] = centres["Price"] - (unit_w + SLASH) / 2
    # Cover every old divider, from before Type to after Discount.
    first = min(heads["Type"] - 29, centres["Type"] - width("Quantity", True) / 2 - 3)
    left = first - 4
    end = heads["Discount"] + 36
    page.draw_rect(fitz.Rect(left, top, end, bottom), color=None, fill=(0, 0, 0))
    edges = [first,
             (centres["Type"] + centres["Quantity"]) / 2,
             (centres["Quantity"] + centres["Price"] - (unit_w + SLASH if unit_w else 0)) / 2 + 1,
             (centres["Price"] + price_w / 2 + centres["Discount"] - width("Discount", True) / 2) / 2,
             divider]
    for x in edges:
        page.draw_line((x, top), (x, bottom), color=(0.2, 0.2, 0.2), width=0.6)
    for name in order:
        writer.put(name, spot[name] - width(name, True) / 2, y, 9, True, (1, 1, 1))


def rewrap(spans, column, limit, warnings, page_index):
    out = []
    rows = sorted({s["y"] for s in spans if column(s) == "Type"})
    text = sorted((s for s in spans if s["bbox"].x0 < 60 and not s["bold"] and s["size"] < 10),
                  key=lambda s: s["y"])
    for row in rows:
        para = [s for s in text if abs(s["y"] - row) < 1.5]
        if not para:
            continue
        for s in text:
            if 10 < s["y"] - para[-1]["y"] < 14.5:
                para.append(s)
        if max(s["bbox"].x1 for s in para) <= limit:
            continue
        x, wrapped = para[0]["bbox"].x0, [""]
        for word in " ".join(s["text"] for s in para).split():
            trial = (wrapped[-1] + " " + word).strip()
            if wrapped[-1] and x + width(trial) > limit:
                wrapped.append(word)
            else:
                wrapped[-1] = trial
        last = row + 13 * (len(wrapped) - 1)
        below = [s["y"] for s in spans if s["y"] > para[-1]["y"] + 1]
        if below and min(below) - last < 10.5:
            warnings.append(f"A long description on page {page_index + 1} may look crowded.")
        for i, part in enumerate(wrapped):
            source = para[min(i, len(para) - 1)]
            out.append((source, x, row + 13 * i, part))
        # Lines that the new wrapping no longer needs are still removed.
        out += [(s, x, s["y"], "") for s in para[len(wrapped):]]
    return out


def total_label(spans, value):
    for o in spans:
        if abs(o["y"] - value["y"]) < 2 and o["bbox"].x1 <= value["bbox"].x0 \
                and o["text"].lower().startswith("total for"):
            return o
    return None


def convert(src, dst, currency, rate, rate_lines, include_price,
            show=("items", "sections", "summary", "total"), hide_tax=False):
    if os.path.abspath(src) == os.path.abspath(dst):
        raise ValueError("The output must be a different file from the original.")
    doc = fitz.open(src)
    incremental = doc.can_save_incrementally()
    if incremental:
        doc.close()
        shutil.copyfile(src, dst)
        doc = fitz.open(dst)
    if doc.needs_pass:
        raise ValueError("This PDF is password protected.")
    # Hand-added text boxes are overlays that Mac viewers draw blurry. Merge
    # them into the page, looking the same, so they render like any other text.
    if any(a.type[0] == fitz.PDF_ANNOT_FREE_TEXT for p in doc for a in p.annots()):
        doc.bake(annots=True, widgets=False)
    all_spans = [spans_of(p) for p in doc]
    total_right, price_centre = find_columns(all_spans)

    warnings, placed, unplaced = [], 0, []
    source_symbol = None
    line_sum, mismatches = Decimal(0), []
    last_summary_y = None
    everything = " ".join(s["text"] for spans in all_spans for s in spans)
    if re.search(r"mid-market rate|\b(USD|EUR|Euro|Dollar) total\b|\b1(\.00)? GBP =", everything, re.I):
        warnings.append("This PDF already contains a currency conversion. Use the "
                        "original export, or the two sets of figures will disagree.")

    if hide_tax:
        remove_tax_rows(doc, all_spans, total_right, warnings)
    grand = find_grand_total(all_spans, total_right,
                             "charge total" if hide_tax else "charge and tax total")

    edge = relayout(doc, all_spans, total_right, currency, rate, show, include_price, warnings)
    price_centre = None
    for spans in all_spans:
        for s in spans:
            if s["text"] == "Price" and s["bold"]:
                price_centre = (s["bbox"].x0 + s["bbox"].x1) / 2
    # The relocated unit prices keep their own centre.
    price_xs = [(s["bbox"].x0 + s["bbox"].x1) / 2 for spans in all_spans for s in spans
                if not s["bold"] and money(s["text"]) and s["bbox"].x0 > 250
                and s["bbox"].x1 < total_right - 40]
    if price_xs:
        price_centre = max(set(map(round, price_xs)), key=list(map(round, price_xs)).count)

    writers = [PageWriter(p, spans) for p, spans in zip(doc, all_spans)]
    summary_page = None
    for index, (writer, spans) in enumerate(zip(writers, all_spans)):
        jobs = []
        for s in spans:
            parsed = money(s["text"])
            if not parsed:
                continue
            value, symbol = parsed
            box = s["bbox"]
            in_total = abs(box.x1 - total_right) < 3
            in_price = price_centre and abs((box.x0 + box.x1) / 2 - price_centre) < 4
            label = [o for o in spans if abs(o["y"] - s["y"]) < 2
                     and o["bbox"].x1 <= box.x0 and money(o["text"]) is None]
            is_section = any(o["text"].lower().startswith("total for") for o in label)
            if not s["bold"] and symbol is None:
                if in_total:
                    if "items" in show:
                        jobs.append(("line", s, value))
                    line_sum += value
                elif in_price and include_price:
                    jobs.append(("price", s, value))
            elif s["bold"] and symbol:
                source_symbol = source_symbol or symbol
                if is_section:
                    if "sections" in show:
                        jobs.append(("section", s, value))
                    if abs(line_sum - value) > Decimal("0.01"):
                        name = next(o["text"] for o in label if o["text"].lower().startswith("total for"))
                        mismatches.append(name.rstrip(":"))
                    line_sum = Decimal(0)
                elif label and "summary" in show:
                    jobs.append(("summary", s, value))

        for kind, s, value in jobs:
            box, y, size, bold, color = s["bbox"], s["y"], s["size"], s["bold"], s["color"]
            text = fmt(value * rate, currency, grouped=kind in ("section", "summary"))
            if kind == "summary":
                # Same row, just left of the pound figure.
                right, slash = box.x0 - SLASH, box.x0 - SLASH / 2
                ok = writer.put_right(text, right, y, size, bold, color)
                if index != summary_page:
                    summary_page, last_summary_y = index, y
                last_summary_y = max(y, last_summary_y)
            elif kind == "price":
                right, slash = box.x0 - SLASH, box.x0 - SLASH / 2
                ok = writer.put_right(text, right, y, size, bold, color)
            else:
                slash = edge + SLASH / 2
                ok = writer.put_right(text, edge, y, size, bold, color)
            if ok:
                placed += 1
                writer.put("/", slash - width("/", bold, size) / 2, y, size, bold, color)
            else:
                unplaced.append(f"page {index + 1}: {s['text']}")

    total_line = None
    if "total" in show:
        if grand:
            total_line = (f"{currency} Total", fmt(grand[1] * rate, currency, True))
            placed += 1
        else:
            warnings.append(f"The quote's total wasn't found, so no {currency} Total line was added.")

    if placed == 0:
        raise ValueError("No prices were found in this PDF.")

    if grand:
        summary_page = grand[0]
    elif summary_page is None:
        summary_page = len(writers) - 1
    last_row = max((s["y"] for s in all_spans[summary_page]
                    if s["bold"] and money(s["text"]) and abs(s["bbox"].x1 - total_right) < 3),
                   default=last_summary_y or 700)
    add_bottom_block(writers, summary_page, last_row, total_line, total_right,
                     rate_lines, hide_tax, warnings)

    if mismatches:
        warnings.append("Please check these sections, the lines read don't add up to "
                        "the section total: " + ", ".join(mismatches))
    if unplaced:
        warnings.append("No room for: " + "; ".join(unplaced))
    if source_symbol and source_symbol == SYMBOLS.get(currency):
        warnings.append(f"The quote is already in {currency}.")

    if incremental:
        doc.saveIncr()
    else:
        warnings.append("This PDF needed repairing, so it was re-saved in full.")
        doc.save(dst, deflate=True)
    return {"placed": placed, "warnings": warnings}


def remove_tax_rows(doc, all_spans, total_right, warnings):
    """Take the "Tax total" and "Charge and tax total" rows off the quote."""
    for page, spans in zip(doc, all_spans):
        gone = []
        for label in spans:
            name = label["text"].lower()
            if not label["bold"] or name not in ("tax total", "charge and tax total"):
                continue
            row = [o for o in spans if abs(o["y"] - label["y"]) < 2
                   and o["bbox"].x0 >= label["bbox"].x0]
            for o in row:
                parsed = money(o["text"])
                if name == "tax total" and parsed and parsed[0] != 0:
                    warnings.append(f"Tax of {o['text']} has been taken off the quote; "
                                    "the total shown now excludes it.")
            gone += row
        for s in gone:
            box = s["bbox"]
            page.add_redact_annot(fitz.Rect(box.x0 + 0.5, s["y"] - 5, box.x1 - 0.5,
                                            s["y"] - 1), fill=False)
        if gone:
            page.apply_redactions(images=0, graphics=0)
            spans[:] = [s for s in spans if not any(s is g for g in gone)]


def find_grand_total(all_spans, total_right, label):
    for index, spans in enumerate(all_spans):
        for s in spans:
            if s["bold"] and s["text"].lower() == label:
                for o in spans:
                    parsed = money(o["text"])
                    if parsed and abs(o["y"] - s["y"]) < 2 and abs(o["bbox"].x1 - total_right) < 3:
                        return index, parsed[0]
    return None


def add_bottom_block(writers, page_no, last_row, total_line, total_right, notes,
                     hide_tax, warnings):
    """The new "<currency> Total" line, with the exchange-rate note beneath it."""
    x = 321
    # Keep clear of the grey divider lines as well as other text.
    rules = []
    for w in {writers[page_no], writers[-1]}:
        lines = [d["rect"] for d in w.page.get_drawings()
                 if d["rect"].height < 3 and d["rect"].width > 100]
        w.taken += [r + (0, -1.5, 0, 1.5) for r in lines]
        if w is writers[page_no]:
            rules = [r.y1 for r in lines if last_row < r.y1 < last_row + 40]

    rows = []  # (baseline offset, [(text, right-aligned?)])
    if total_line:
        rows.append((0, [(total_line[0], False), (total_line[1], True)]))
    first = 16 if total_line else 0
    rows += [(first + 10 * i, [(t, False)]) for i, t in enumerate(notes)]
    if not rows:
        return

    # With the tax rows gone the total takes their place; otherwise it goes
    # just under the divider.
    if total_line and hide_tax:
        start = last_row + 20
    elif rules:
        start = min(rules) + 13
    else:
        start = last_row + 22

    page = writers[page_no]
    # (writer, baseline, left edge, right edge): right-hand column first, then
    # the empty space on the left, then the final page.
    targets = [(page, start, x, total_right), (page, start, 34, 275)]
    if writers[-1] is not page:
        targets.append((writers[-1], 250, x, total_right))
    for writer, y, left, right_edge in targets:
        while y + rows[-1][0] < writer.page.rect.y1 - 22:
            placed = [(t, right_edge - width(t, True) if right else left, y + dy)
                      for dy, parts in rows for t, right in parts]
            if all(writer.free(writer.box(t, px, py, 9, True) + (0, -0.5, 0, 0.5))
                   for t, px, py in placed):
                for t, px, py in placed:
                    writer.put(t, px, py, 9, True)
                return
            y += 4
    warnings.append("No room at the bottom for the total and exchange-rate note; "
                    "they were NOT added.")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("source")
    ap.add_argument("output")
    ap.add_argument("--currency", required=True)
    ap.add_argument("--rate", required=True, help="units of target per 1 quote unit")
    ap.add_argument("--note", action="append", default=[], help="rate note line")
    ap.add_argument("--unit-price", action="store_true")
    ap.add_argument("--no-tax", action="store_true", help="remove the tax total rows")
    for part in ("items", "sections", "summary", "total"):
        ap.add_argument(f"--no-{part}", action="store_true")
    a = ap.parse_args()
    show = tuple(p for p in ("items", "sections", "summary", "total") if not getattr(a, f"no_{p}"))
    try:
        rate = Decimal(a.rate)
        if rate <= 0:
            raise ValueError("The exchange rate must be above zero.")
        result = convert(a.source, a.output, a.currency, rate, a.note, a.unit_price, show, a.no_tax)
    except Exception as e:
        print(json.dumps({"error": str(e)}))
        sys.exit(1)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
