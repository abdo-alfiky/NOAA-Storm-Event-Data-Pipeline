#!/usr/bin/env bash
#
#
# pipeline.sh - Downloads NOAA Storm Events "details" CSV.GZ files for one or more years,
# decompresses them, and converts them to GeoParquet using ogr2ogr/GDAL.
#
# NOAA publishes files named like:
#   StormEvents_details-ftp_v1.0_d${YEAR}_c${CREATED_DATE}.csv.gz
#
# The "c${CREATED_DATE}" portion changes whenever NOAA reprocesses/updates a
# year's data, so this script doesn't hardcode it. Instead it scrapes the
# directory listing each run and picks the correct (most recent) file for
# the requested year(s).
#
#
# Usage:   ./pipeline.sh [YEAR]
#
# Example: ./pipeline.sh 2024
#          ./pipeline.sh 2023
#          ./pipeline.sh 2018 2019 2020
#          ./pipeline.sh 2015-2020      # inclusive range
#          ./pipeline.sh 2015-2020 2023 # mix of ranges and single years
#           (add -f or --force to any of the above to redo existing steps)
#
# Output layout:
#   data/raw/StormEvents_details-ftp_v1.0_d2023_c20240101.csv.gz
#   data/processed/StormEvents_details-ftp_v1.0_d2023_c20240101.csv
#   data/processed/StormEvents_details-ftp_v1.0_d2023_c20240101.parquet
#
#
# Requires: bash, curl, gunzip, ogr2ogr (GDAL >= 3.5)
#
#
set -euo pipefail

# -----------------------------------------------------------------------------
# Config
# -----------------------------------------------------------------------------

BASE_URL="https://www.ncei.noaa.gov/pub/data/swdi/stormevents/csvfiles"
RAW_DIR="data/raw"
PROCESSED_DIR="data/processed"

# Column names used by NOAA Storm Events "details" files for event location.
# These are passed to ogr2ogr's CSV driver so it can build point geometries.
X_COL="BEGIN_LON"
Y_COL="BEGIN_LAT"

# --- Parse arguments ---------------------------------------------------------
FORCE=0
RAW_ARGS=()

for arg in "$@"; do
    case "$arg" in
        -f|--force)
            FORCE=1
            ;;
        -h|--help)
            echo "Usage: $(basename "$0") YEAR [YEAR ... | START-END ...] [-f|--force]"
            exit 0
            ;;
        *)
            RAW_ARGS+=("$arg")
            ;;
    esac
done

if [[ "${#RAW_ARGS[@]}" -eq 0 ]]; then
    echo "Usage: $(basename "$0") YEAR [YEAR ... | START-END ...] [-f|--force]"
    exit 1
fi

# Expand each argument into one or more years. Accepts "YYYY" or "YYYY-YYYY".
expand_years() {
    local arg="$1"
    if [[ "$arg" =~ ^[0-9]{4}$ ]]; then
        echo "$arg"
    elif [[ "$arg" =~ ^([0-9]{4})-([0-9]{4})$ ]]; then
        local start="${BASH_REMATCH[1]}"
        local end="${BASH_REMATCH[2]}"
        if (( start > end )); then
            echo "ERROR: invalid range '$arg': start year is after end year" >&2
            return 1
        fi
        seq "$start" "$end"
    else
        echo "ERROR: invalid year/range argument: '$arg'" >&2
        return 1
    fi
}

YEARS=()
for arg in "${RAW_ARGS[@]}"; do
    while IFS= read -r y; do
        YEARS+=("$y")
    done < <(expand_years "$arg")
done

# De-duplicate while preserving order.
UNIQUE_YEARS=()
for y in "${YEARS[@]}"; do
    skip=0
    for existing in "${UNIQUE_YEARS[@]:-}"; do
        [[ "$existing" == "$y" ]] && skip=1 && break
    done
    [[ "$skip" -eq 0 ]] && UNIQUE_YEARS+=("$y")
done

# --- Check dependencies -------------------------------------------------------
for cmd in curl gunzip ogr2ogr; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: required command not found: $cmd"
        exit 1
    fi
done

if ! ogr2ogr --formats 2>/dev/null | grep -qi 'Parquet'; then
    echo "ERROR: ogr2ogr does not appear to support the Parquet driver."
    echo "Install/upgrade GDAL with Arrow+Parquet support (GDAL >= 3.5)."
    exit 1
fi


# -----------------------------------------------------------------------------
# Step 1: Set up directories
# -----------------------------------------------------------------------------

echo "[1/4] Setting up directories"
# Use mkdir -p to create RAW_DIR and PROCESSED_DIR. Both should be
# safe to call even if the directories already exist.
mkdir -p "$RAW_DIR" "$PROCESSED_DIR"

echo "📁 Data directory: '${RAW_DIR}' and '${PROCESSED_DIR}' are ready." 

# -----------------------------------------------------------------------------
# Step 2: Download the raw file (PER-YEAR PIPELINE)
# -----------------------------------------------------------------------------
process_year() {
    local YEAR="$1"

    echo "=== Processing year ${YEAR} ==="


    echo "[2/4] Downloading ${YEAR}"

    # Scrape the directory listing to find the current filename for this
    # year, since the "c${CREATED_DATE}" suffix changes whenever NOAA
    # updates the file.
    local LISTING
    LISTING=$(curl -fsSL "${BASE_URL}/") || {
        echo "ERROR: failed to fetch directory listing from ${BASE_URL}/"
        return 1
    }

    local REMOTE_FNAME
    REMOTE_FNAME=$(grep -oE "StormEvents_details-ftp_v1\.0_d${YEAR}_c[0-9]{8}\.csv\.gz" <<<"$LISTING" \
        | sort -u | tail -n 1)

    if [[ -z "$REMOTE_FNAME" ]]; then
        echo "ERROR: no StormEvents details file found for year ${YEAR}"
        return 1
    fi

    echo "Step 2: Found remote file: ${REMOTE_FNAME}"

    local GZ_PATH="${RAW_DIR}/${REMOTE_FNAME}"

    # Use curl to download URL into RAW_GZ. Suggested flags:
    #   -L       follow redirects
    #   -o       write to a specific output file path
    #   --fail   exit non-zero on HTTP errors (4xx/5xx)
    if [[ -f "$GZ_PATH" && "$FORCE" -eq 0 ]]; then
        echo "Step 2: Done. Raw file already exists, skipping download: ${GZ_PATH}"
    else
        curl -fsSL -o "${GZ_PATH}.part" "${BASE_URL}/${REMOTE_FNAME}"
        mv "${GZ_PATH}.part" "$GZ_PATH"
        echo "Step 2: Done. Saved raw file to ${GZ_PATH}"
    fi


    # -----------------------------------------------------------------------------
    # Step 3: Decompress
    # -----------------------------------------------------------------------------

    echo "[3/4] Decompressing ${GZ_PATH}..."
    
    # Use gunzip to decompress RAW_GZ into RAW_CSV.
    # The -k flag keeps the original .gz so the pipeline can rerun.
    # Skip this step if RAW_CSV already exists.
    
    local CSV_NAME="${REMOTE_FNAME%.gz}"
    local CSV_PATH="${PROCESSED_DIR}/${CSV_NAME}"

    if [[ -f "$CSV_PATH" && "$FORCE" -eq 0 ]]; then
        echo "Step 3: Done. CSV already exists, skipping decompression: ${CSV_PATH}"
    else
        gunzip -k -c "$GZ_PATH" > "${CSV_PATH}.part"
        mv "${CSV_PATH}.part" "$CSV_PATH"
        echo "Step 3: Done. Decompressed to ${CSV_PATH}"
    fi
# -----------------------------------------------------------------------------
# Step 4: Convert CSV to GeoParquet
# -----------------------------------------------------------------------------

    echo "[4/4] Converting ${CSV_PATH} to GeoParquet..."

    local PARQUET_PATH="${PROCESSED_DIR}/storms_${YEAR}.parquet"


    # Use ogr2ogr to convert RAW_CSV into a GeoParquet file at OUT_PARQUET.
    #
    # The CSV uses BEGIN_LON / BEGIN_LAT for the storm start point. ogr2ogr can
    # pick those up if you tell it the column names with -oo:
    #
    #   -oo X_POSSIBLE_NAMES=BEGIN_LON
    #   -oo Y_POSSIBLE_NAMES=BEGIN_LAT
    #
    # The data is in WGS 84 (EPSG:4326). Set that explicitly with -a_srs.
    #
    # Use -f Parquet for the output format.
    #
    if [[ -f "$PARQUET_PATH" && "$FORCE" -eq 0 ]]; then
        echo "Step 4: Done. Parquet already exists, skipping conversion: ${PARQUET_PATH}"
    else
        rm -f "${PARQUET_PATH}.part"
        ogr2ogr \
            -f "Parquet" \
            "${PARQUET_PATH}.part" \
            "$CSV_PATH" \
            -a_srs EPSG:4326 \
            -oo AUTODETECT_TYPE=YES \
            -oo EMPTY_STRING_AS_NULL=YES \
            -oo X_POSSIBLE_NAMES="${X_COL}" \
            -oo Y_POSSIBLE_NAMES="${Y_COL}" \
            -oo KEEP_GEOM_COLUMNS=NO \
            -lco GEOMETRY_ENCODING=WKB \
            -nln "storm_events_${YEAR}"
        mv "${PARQUET_PATH}.part" "$PARQUET_PATH"
        
        echo "Step 4: Done. Wrote GeoParquet to ${PARQUET_PATH}"
    fi

    echo "=== Finished year ${YEAR} ==="
}

# ==============================================================================
# MAIN LOOP
# ==============================================================================

FAILURES=0
for YEAR in "${UNIQUE_YEARS[@]}"; do
    if ! process_year "$YEAR"; then
        echo "ERROR: processing failed for year ${YEAR}"
        FAILURES=$((FAILURES + 1))
    fi
done

if [[ "$FAILURES" -gt 0 ]]; then
    echo "Completed with ${FAILURES} failure(s)."
    exit 1
fi

echo "All requested years processed successfully."


# echo "Done. Output: ${OUT_PARQUET}"
# echo "Open it in DuckDB:"
# echo "  duckdb -c \"INSTALL spatial; LOAD spatial; SELECT COUNT(*) FROM read_parquet('${OUT_PARQUET}');\""
