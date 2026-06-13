# NOAA Storms Pipeline

A one-command pipeline that downloads a year of NOAA Storm Events data, converts it to GeoParquet, and lands it ready for analysis in DuckDB, GeoPandas, or QGIS.

## What it does

`pipeline.sh` takes a year, pulls the raw `details` file from NOAA's public archive, decompresses it, and converts it to a single GeoParquet file at `data/processed/storms_{YEAR}.parquet`.

Total runtime: about 90 seconds for a typical year on a home internet connection.

## The data

- **Source:** [NOAA Storm Events Database](https://www.ncei.noaa.gov/data/storm-events/)
- **License:** Public domain (US federal data)
- **What's in it:** every recorded storm event in the United States for the given year, including type, location, and damages

## How to run it

Requires GDAL (for `ogr2ogr`) and standard Unix utilities (`curl`, `gunzip`).

```bash
git clone https://github.com/abdo-alfiky/NOAA-Storm-Event-Data-Pipeline.git
cd NOAA-Storm-Event-Data-Pipeline
chmod +x pipeline.sh
./pipeline.sh
```

To run for a specific year:

```bash
./pipeline.sh 2023
```

## What I learned

- Initializing the system and the repo
- creating the main automation structure
- understanding the structure of the NOAA storm events csv data and creating the scheme for the automation
- autumating the script to allow pulling multiple years all at once and storing each storm event year record in its own Geoparquet file.

## Stack

- bash
- curl
- GDAL / ogr2ogr
- GeoParquet
