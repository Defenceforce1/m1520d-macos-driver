#!/usr/bin/env python3
"""Create an A4 test PDF using only the Python standard library."""

import argparse
from pathlib import Path


def make_pdf(pages, label="native IPP", orientation_marker=False):
    page_ids = [4 + index * 2 for index in range(pages)]
    kids = ' '.join(f'{index} 0 R' for index in page_ids)
    objects = [
        b'<< /Type /Catalog /Pages 2 0 R >>',
        f'<< /Type /Pages /Kids [{kids}] /Count {pages} >>'.encode(),
        b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    ]
    for number, page_id in enumerate(page_ids, start=1):
        title = f'M1520D {label} - page {number} of {pages}'
        content = (f'BT /F1 14 Tf 50 780 Td ({title}) Tj ET\n'
                   '0 g 50 766 220 1 re f\n')
        if orientation_marker:
            side = {1: 'FRONT 1', 2: 'BACK 2', 3: 'FRONT 3'}[number]
            flip = ('Turn over the short top edge like a calendar.' if label == 'short-edge duplex'
                    else 'Turn over the long side edge like a book.')
            content += (
                '0 g 297 747 m 248 687 l 277 687 l 277 621 l '
                '317 621 l 317 687 l 346 687 l h f\n'
                f'BT /F1 44 Tf 180 537 Td ({side}) Tj ET\n'
                'BT /F1 16 Tf 200 491 Td (ARROW = TOP) Tj ET\n'
                f'BT /F1 14 Tf 93 161 Td ({flip}) Tj ET\n'
            )
        stream = content.encode()
        objects.append((f'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] '
                        f'/Resources << /Font << /F1 3 0 R >> >> '
                        f'/Contents {page_id + 1} 0 R >>').encode())
        objects.append(f'<< /Length {len(stream)} >>\nstream\n'.encode() + stream + b'endstream')
    pdf = bytearray(b'%PDF-1.4\n')
    offsets = []
    for number, obj in enumerate(objects, start=1):
        offsets.append(len(pdf))
        pdf.extend(f'{number} 0 obj\n'.encode() + obj + b'\nendobj\n')
    xref_offset = len(pdf)
    count = len(objects) + 1
    pdf.extend(f'xref\n0 {count}\n0000000000 65535 f \n'.encode())
    for offset in offsets:
        pdf.extend(f'{offset:010d} 00000 n \n'.encode())
    pdf.extend(f'trailer\n<< /Size {count} /Root 1 0 R >>\n'
               f'startxref\n{xref_offset}\n%%EOF\n'.encode())
    return pdf


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--pages', type=int, choices=(1, 2, 3), default=1)
    parser.add_argument('--label', choices=('native IPP', 'long-edge duplex', 'short-edge duplex'), default='native IPP')
    parser.add_argument('--orientation-marker', action='store_true')
    arguments = parser.parse_args()
    arguments.output.write_bytes(make_pdf(arguments.pages, arguments.label, arguments.orientation_marker))
