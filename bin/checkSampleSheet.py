#!/usr/bin/env python3

import argparse
import csv
import os
import sys

def parse_args():
    parser = argparse.ArgumentParser(description='Process commandline opts.')
    parser.add_argument("--input", required=True)
    parser.add_argument("--log", required=True)
    return parser.parse_args()

def main():
    args = parse_args()
    print(f"INFO: input = {args.input}")
    print(f"INFO: log   = {args.log}")

    filename_base = os.path.splitext(os.path.basename(args.input))[0]
    parts = filename_base.split('_', 3)

    is_rawdata = len(parts) == 4
    expected_meta = {}
    if is_rawdata:
        expected_meta = {
            'sequencingStartDate': parts[0],
            'sequencer': parts[1],
            'run': parts[2],
            'flowcell': parts[3],
        }

    required_cols = [
        'externalSampleID', 'project', 'sequencer', 'sequencingStartDate',
        'flowcell', 'run', 'lane', 'seqType', 'capturingKit', 'barcode', 'barcodeType'
    ]
    none_allowed_cols = {'capturingKit', 'barcode', 'barcodeType'}
    no_space_cols = ['sequencingStartDate', 'flowcell', 'run', 'sequencer']

    errors = []
    has_rows = False

    with open(args.input, 'r', newline='') as f:
        reader = csv.DictReader(f)
        
        fieldnames = reader.fieldnames or []
        missing_cols = [col for col in required_cols if col not in fieldnames]
        if missing_cols:
            for col in missing_cols:
                errors.append(f"ERROR: Required column is missing (or has a trailing space): {col}.")
        else:
            for line_num, row in enumerate(reader, start=1):
                has_rows = True

                # Check empty values
                for col in required_cols:
                    if row[col] == "":
                        if col in none_allowed_cols:
                            errors.append(f'ERROR on line {line_num}: Variable {col} is empty! Please fill in "None" (to make sure it is not missing).')
                        else:
                            errors.append(f'ERROR on line {line_num}: Variable {col} is empty!')

                # Check if there are spaces
                for col in no_space_cols:
                    if ' ' in row[col]:
                        errors.append(f"ERROR on line {line_num}: Variable {col} ('{row[col]}') contains spaces!")

                # Check if metadata matches filename
                if is_rawdata:
                    for col, expected_val in expected_meta.items():
                        if row[col] != expected_val:
                            errors.append(
                                f"ERROR on line {line_num}: {col} value in samplesheet ({row[col]}) "
                                f"does not match {col} in filename ({expected_val})."
                            )

    if not has_rows and not missing_cols:
        errors.append("File is empty?!")

    with open(args.log, 'w') as w:
        if not errors:
            w.write("OKAY")
            if not is_rawdata:
                w.write("projectSamplesheet")
            sys.exit(0)
        else:
            error_msg = '\n'.join(errors)
            print(error_msg)
            w.write(error_msg)
            sys.exit(1)

if __name__ == "__main__":
    main()