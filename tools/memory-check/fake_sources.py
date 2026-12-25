"""Invented weather data for the memory check of the radar service (no real DWD/EUMETSAT/OPERA/NOAA data).

`python fake_sources.py generate DIR` writes one OPERA-shaped HDF5 and one NOAA-shaped NetCDF-4 file in the real grid sizes
(needs numpy, h5py, netCDF4). `python fake_sources.py serve DIR` answers the WMS, OPERA and NOAA requests on port 8000.
"""
import re
import struct
import sys
import zlib
from datetime import datetime, timedelta, timezone
from functools import lru_cache
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import numpy as np

EUMETSAT_LAYERS = ("rgb_geocolour", "clm", "vis06_hrfi")


def blobs(height, width, seed, scale=64):
    """Smooth random field 0..1 (rain or cloud shaped)."""
    rng = np.random.default_rng(seed)
    coarse = rng.random((height // scale + 2, width // scale + 2), dtype=np.float32)
    y = np.linspace(0, coarse.shape[0] - 1.001, height, dtype=np.float32)
    x = np.linspace(0, coarse.shape[1] - 1.001, width, dtype=np.float32)
    y0, x0 = y.astype(np.int32), x.astype(np.int32)
    fy, fx = (y - y0)[:, None], (x - x0)[None, :]
    top = coarse[y0][:, x0] * (1 - fx) + coarse[y0][:, x0 + 1] * fx
    bottom = coarse[y0 + 1][:, x0] * (1 - fx) + coarse[y0 + 1][:, x0 + 1] * fx
    return top * (1 - fy) + bottom * fy


@lru_cache(maxsize=16)
def png(width, height, transparent, variant):
    field = blobs(height, width, variant)
    if transparent:  # rain map: coloured echoes on a transparent background
        rgba = np.zeros((height, width, 4), np.uint8)
        for limit, colour in ((0.55, (51, 255, 255)), (0.65, (1, 153, 52)), (0.75, (255, 255, 1)), (0.85, (254, 0, 0))):
            rgba[field > limit] = (*colour, 255)
    else:  # satellite image: grey with fine noise (compresses badly, like a real one), never pure black
        noise = np.random.default_rng(variant).integers(0, 24, (height, width), dtype=np.uint8)
        grey = (field * 200).astype(np.uint8) + noise + 20
        rgba = np.dstack([grey, grey, grey, np.full_like(grey, 255)])
    raw = np.empty((height, width * 4 + 1), np.uint8)
    raw[:, 0] = 0
    raw[:, 1:] = rgba.reshape(height, -1)

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw.tobytes(), 3)) + chunk(b"IEND", b"")


def generate(directory):
    import h5py
    import netCDF4

    out = Path(directory)
    out.mkdir(parents=True, exist_ok=True)
    # OPERA CIRRUS composite: 3800 x 4400 float64 dBZ, LAEA, 1 km
    # dBZ in 0.5 steps where it rains, "undetect" elsewhere (keeps the file near the size of a real one)
    field = blobs(4400, 3800, 7).astype(np.float64)
    values = np.where(field > 0.55, np.round((field - 0.55) * 240) / 2, -8888000.0)
    values[:300] = -9999000.0
    with h5py.File(out / "opera.h5", "w", libver="earliest") as f:
        where = f.create_group("where")
        where.attrs["projdef"] = np.bytes_("+proj=laea +lat_0=55.0 +lon_0=10.0 +x_0=1950000.0 +y_0=-2100000.0 +units=m +ellps=WGS84")
        where.attrs["xscale"] = np.float64(1000)
        where.attrs["yscale"] = np.float64(1000)
        data1 = f.create_group("dataset1/data1")
        data1.create_dataset("data", data=values, chunks=(550, 475), compression="gzip", compression_opts=4)
        what = data1.create_group("what")
        what.attrs["quantity"] = np.bytes_("DBZH")
        for name, value in (("gain", 1.0), ("offset", 0.0), ("nodata", -9999000.0), ("undetect", -8888000.0)):
            what.attrs[name] = np.float64(value)
    # NOAA rain rate: int16 RRQPE and int8 DQF, 6501 x 18000, deflate chunks
    with netCDF4.Dataset(out / "noaa.nc", "w", format="NETCDF4") as nc:
        nc.createDimension("Rows", 6501)
        nc.createDimension("Columns", 18000)
        rate = nc.createVariable("RRQPE", "i2", ("Rows", "Columns"), zlib=True, complevel=4, chunksizes=(500, 1000), fill_value=-9990)
        rate.scale_factor = np.float32(0.1)
        rate.add_offset = np.float32(0.0)
        rate.set_auto_maskandscale(False)
        field = blobs(6501, 18000, 11, 128)
        rate[:] = np.where(field > 0.6, ((field - 0.6) * 1500).astype(np.int16), np.int16(0))
        quality = nc.createVariable("DQF", "i1", ("Rows", "Columns"), zlib=True, complevel=4, chunksizes=(500, 1000))
        quality.set_auto_maskandscale(False)
        quality[:] = np.zeros((6501, 18000), np.int8)
    for name in ("opera.h5", "noaa.nc"):
        print(name, (out / name).stat().st_size)


def capabilities():
    now = datetime.now(timezone.utc)
    end = (now - timedelta(minutes=20)).strftime("%Y-%m-%dT%H:%M:00Z")
    start = (now - timedelta(days=5)).strftime("%Y-%m-%dT%H:%M:00Z")
    layers = "".join(
        f'<Layer><Name>{name}</Name><Dimension name="time">{start}/{end}/PT5M</Dimension></Layer>' for name in EUMETSAT_LAYERS)
    return f"<WMS_Capabilities><Capability>{layers}</Capability></WMS_Capabilities>".encode()


def noaa_listing(prefix):
    y, m, d, h = prefix.strip("/").split("/")[-4:]
    keys = "".join(
        f"<Contents><Key>{prefix}RRQPE-INST-GLB-5_v1_blend_s{y}{m}{d}{h}{minute:02d}000_e0_c0.nc</Key></Contents>"
        for minute in range(0, 60, 10))
    return f"<ListBucketResult>{keys}</ListBucketResult>".encode()


class Handler(BaseHTTPRequestHandler):
    directory = Path(".")

    def do_GET(self):
        url = urlparse(self.path)
        query = {k.lower(): v[0] for k, v in parse_qs(url.query).items()}
        if query.get("request") == "GetCapabilities":
            return self.reply(capabilities(), "text/xml")
        if query.get("request") == "GetMap":
            stamp = int(re.sub(r"\D", "", query.get("time", "0")) or 0)
            transparent = query.get("transparent", "").upper() == "TRUE"
            return self.reply(png(int(query["width"]), int(query["height"]), transparent, stamp // 100 % 3), "image/png")
        if url.path.endswith(".h5"):
            return self.reply((self.directory / "opera.h5").read_bytes(), "application/x-hdf5")
        if "prefix" in query:
            return self.reply(noaa_listing(query["prefix"]), "text/xml")
        if url.path.endswith(".nc"):
            return self.reply((self.directory / "noaa.nc").read_bytes(), "application/x-netcdf")
        self.send_error(404)

    def reply(self, body, content_type):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    mode, directory = sys.argv[1], sys.argv[2]
    if mode == "generate":
        generate(directory)
    else:
        Handler.directory = Path(directory)
        ThreadingHTTPServer(("", 8000), Handler).serve_forever()
