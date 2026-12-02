"""Analyze project WM_01100 for missing or out-of-date PDFs and DXFs."""

import sys
import os
from datetime import datetime

# Add parent directory to path to import app modules
sys.path.insert(0, os.path.dirname(__file__))

from app.services.supabase import get_supabase_admin
from supabase import Client

def analyze_project_files(project_code: str = 'WM_01100'):
    """Analyze files for a given project."""
    client: Client = get_supabase_admin()

    # 1. Find the project
    print(f"\n{'='*80}")
    print(f"Analyzing Project: {project_code}")
    print(f"{'='*80}\n")

    project_result = client.table('mrp_projects').select('*').eq('project_code', project_code).execute()

    if not project_result.data:
        print(f"ERROR: Project {project_code} not found!")
        return

    project = project_result.data[0]
    print(f"Project ID: {project['id']}")
    print(f"Description: {project.get('description', 'N/A')}")
    print(f"Status: {project.get('status', 'N/A')}")
    print(f"Due Date: {project.get('due_date', 'N/A')}")

    # 2. Get all parts in the project
    parts_result = client.table('mrp_project_parts').select(
        'item_id, quantity, items(id, item_number, name, material, thickness, revision, iteration)'
    ).eq('project_id', project['id']).execute()

    if not parts_result.data:
        print("\nNo parts found in this project!")
        return

    total_parts = len(parts_result.data)
    print(f"\nTotal Parts: {total_parts}")
    print(f"\n{'='*80}")

    # Statistics
    sheet_metal_parts = []
    parts_with_dxf = []
    parts_without_dxf = []
    parts_with_pdf = []
    parts_without_pdf = []
    parts_with_step = []
    parts_without_step = []
    out_of_date_files = []

    # 3. For each part, check files
    for part_entry in parts_result.data:
        item = part_entry['items']
        item_id = item['id']
        item_number = item['item_number']
        item_name = item['name']
        thickness = item.get('thickness')

        # Get all files for this item
        files_result = client.table('files').select('*').eq('item_id', item_id).execute()
        files = files_result.data

        # Categorize files by type
        dxf_files = [f for f in files if f['file_type'] == 'DXF']
        pdf_files = [f for f in files if f['file_type'] == 'PDF']
        step_files = [f for f in files if f['file_type'] == 'STEP']

        # Track sheet metal parts
        is_sheet_metal = thickness is not None and thickness > 0
        if is_sheet_metal:
            sheet_metal_parts.append(item_number)

        # Track DXF status
        if dxf_files:
            parts_with_dxf.append(item_number)
        else:
            parts_without_dxf.append(item_number)

        # Track PDF status
        if pdf_files:
            parts_with_pdf.append(item_number)
        else:
            parts_without_pdf.append(item_number)

        # Track STEP status
        if step_files:
            parts_with_step.append(item_number)
        else:
            parts_without_step.append(item_number)

        # Check for out-of-date files (STEP newer than DXF or PDF)
        if step_files:
            latest_step = max(step_files, key=lambda f: f['created_at'])
            step_time = datetime.fromisoformat(latest_step['created_at'].replace('Z', '+00:00'))

            if dxf_files:
                latest_dxf = max(dxf_files, key=lambda f: f['created_at'])
                dxf_time = datetime.fromisoformat(latest_dxf['created_at'].replace('Z', '+00:00'))
                if step_time > dxf_time:
                    out_of_date_files.append({
                        'item_number': item_number,
                        'issue': 'STEP newer than DXF',
                        'step_date': latest_step['created_at'],
                        'dxf_date': latest_dxf['created_at']
                    })

            if pdf_files:
                latest_pdf = max(pdf_files, key=lambda f: f['created_at'])
                pdf_time = datetime.fromisoformat(latest_pdf['created_at'].replace('Z', '+00:00'))
                if step_time > pdf_time:
                    out_of_date_files.append({
                        'item_number': item_number,
                        'issue': 'STEP newer than PDF',
                        'step_date': latest_step['created_at'],
                        'pdf_date': latest_pdf['created_at']
                    })

    # Print Summary
    print("\nSUMMARY")
    print(f"{'='*80}\n")

    print(f"Total Parts in Project: {total_parts}")
    print(f"Sheet Metal Parts (have thickness): {len(sheet_metal_parts)}")
    print()

    print(f"Parts WITH DXF: {len(parts_with_dxf)}")
    print(f"Parts WITHOUT DXF: {len(parts_without_dxf)}")
    if parts_without_dxf:
        # Check which missing DXF parts are sheet metal
        sm_without_dxf = [p for p in parts_without_dxf if p in sheet_metal_parts]
        if sm_without_dxf:
            print(f"  [!]  Sheet metal parts missing DXF: {len(sm_without_dxf)}")
    print()

    print(f"Parts WITH PDF: {len(parts_with_pdf)}")
    print(f"Parts WITHOUT PDF: {len(parts_without_pdf)}")
    print()

    print(f"Parts WITH STEP: {len(parts_with_step)}")
    print(f"Parts WITHOUT STEP: {len(parts_without_step)}")
    print()

    if out_of_date_files:
        print(f"[!] Potentially Out-of-Date Files: {len(out_of_date_files)}")
        print()

    # Detailed Listings
    print(f"\n{'='*80}")
    print("DETAILED LISTINGS")
    print(f"{'='*80}\n")

    # Sheet metal parts without DXF
    sm_without_dxf = [p for p in parts_without_dxf if p in sheet_metal_parts]
    if sm_without_dxf:
        print(f"\n[!]  SHEET METAL PARTS MISSING DXF ({len(sm_without_dxf)}):")
        print("-" * 80)
        for item_num in sorted(sm_without_dxf):
            print(f"  - {item_num}")

    # All parts without PDF
    if parts_without_pdf:
        print(f"\n[!]  PARTS MISSING PDF ({len(parts_without_pdf)}):")
        print("-" * 80)
        for item_num in sorted(parts_without_pdf):
            print(f"  - {item_num}")

    # Parts without STEP
    if parts_without_step:
        print(f"\n[!]  PARTS MISSING STEP ({len(parts_without_step)}):")
        print("-" * 80)
        for item_num in sorted(parts_without_step):
            print(f"  - {item_num}")

    # Out-of-date files
    if out_of_date_files:
        print(f"\n[!]  POTENTIALLY OUT-OF-DATE FILES ({len(out_of_date_files)}):")
        print("-" * 80)
        for entry in out_of_date_files:
            print(f"  - {entry['item_number']}: {entry['issue']}")
            if 'dxf_date' in entry:
                print(f"    STEP: {entry['step_date']} | DXF: {entry['dxf_date']}")
            if 'pdf_date' in entry:
                print(f"    STEP: {entry['step_date']} | PDF: {entry['pdf_date']}")

    print(f"\n{'='*80}\n")

if __name__ == '__main__':
    analyze_project_files('WM_01100')
