# Eutykos

Eutykos serves container images on demand: a container starts before its image is complete on the node. This glossary fixes the words for image formats and for loading and caching image data.

## Language

### Image formats

**RAFS**:
The default image format: metadata the kernel can mount as EROFS, over data stored in chunks. Technical name: RAFS v6.
_Avoid_: v2, v6, Nydus v2 format, EROFS format

**Legacy RAFS**:
The older RAFS that only a FUSE file system can read. Technical name: RAFS v5.
_Avoid_: v5, RAFS 5, old format

**Chunk-group format**:
The image format of upstream's Nydus v3: plain EROFS metadata over data that is compressed and checked in chunk groups. Technical name: `nydus-fs-version` 7.
_Avoid_: v3, v3 format, v7, upstream format, native EROFS

### Where the file data is

**Repacked data**:
File data that a conversion wrote into new Nydus blobs.
_Avoid_: native image, native mode, full conversion, standard mode

**Original-layer data**:
File data that stays in the unchanged layers of the OCI image, with only a bootstrap and zran indexes added. Technical names: zran, `--oci-ref`, `targz-ref`.
_Avoid_: zran image, zran artifact, OCI ref image, indexed image

### Image data

**Bootstrap**:
The file that holds an image's whole file tree and says which chunks each file consists of. It contains no file data.
_Avoid_: meta blob, metadata blob

**Blob**:
A file with the data of an image, named by its digest. For an original image, each layer is a blob.
_Avoid_: data file (that is the cache file), blob file

**Chunk**:
A piece of a file's data with its own place in a blob. It is the smallest part that can be ready in a cache file.
_Avoid_: segment, block (blocks are EROFS's unit)

**Batch**:
Several small chunks that are compressed together and can only be decoded together.
_Avoid_: batch chunk, chunk batch; "batch" for the size of a request

**Zran context**:
A point in a compressed original layer where decoding can start, with what the decoder needs to know there.
_Avoid_: gzip context, inflate context, frame-aligned context

**Zran index**:
A small blob made for one original layer, which lists the layer's chunks and, for a compressed layer, its zran contexts.
_Avoid_: index blob, zran index blob, meta blob

### Cache

**Cache file**:
The file on the node that holds a blob's data uncompressed. It is sparse until all of its chunks are ready.
_Avoid_: data file, blob file; "device file" except for the link that EROFS opens

**Blob meta**:
The local file next to a cache file that says where each chunk is in the blob and in the cache file.
_Avoid_: compression context table, meta blob

**Chunk map**:
The local file next to a cache file that records which chunks are ready.
_Avoid_: bitmap, ready map

**Ready**:
The state of a chunk whose data is in the cache file and can be served.
_Avoid_: cached, present, downloaded

**Fill**:
Making chunks of a cache file ready, wherever the data comes from. A fetch is the part of a fill that asks the backend.
_Avoid_: fetch, load or persist for the whole step

**Lender**:
Another image's cache file of the same blob, from which chunks are copied instead of being fetched.
_Avoid_: donor, source cache, shared cache

### Loading before a read

**On-demand fill**:
A fill that a waiting read caused.
_Avoid_: lazy loading, lazy pulling

**Prefetch**:
Fetching chosen data ahead of reads on the FUSE path, as the image or a prefetch list asks for.
_Avoid_: warm-up, preload

**Warm-up**:
Filling, after a fanotify mount, the chunks of the files an access profile names.
_Avoid_: prefetch, preheat

**Access profile**:
The files a container of an image opened while it started, in order, as recorded on the node.
_Avoid_: prefetch profile, access pattern, recording; "profile" alone, which is the deployment profile

**Prefetch list**:
Files someone names for prefetch, in a pod annotation or on the command line.
_Avoid_: prefetch hints, prefetch patterns

**Prefetch table**:
The list of files to prefetch that is stored inside a bootstrap.
_Avoid_: prefetch list, prefetch hints

**Prefetch blob**:
An extra blob in an image that holds copies of the data its start needs, next to each other.
_Avoid_: start blob, optimized blob

### Where data comes from

**Backend**:
The configured place an image's blobs are fetched from: a registry, an object store or a local directory.
_Avoid_: origin, remote; "backend" for a filesystem driver

**Peer mirror**:
A server on the node that hands out content other nodes of the cluster already have.
_Avoid_: mirror, embedded registry, Spegel (one product that does this)

### Node-local acceleration

**Sidecar**:
What a node makes from an original image so that it can be served on demand: a bootstrap and the zran indexes, stored in containerd under a name derived from the image's manifest.
_Avoid_: artifact, accelerated image; "sidecar" for helper programs

**Base conversion**:
The background job that makes a sidecar from an image's layers.
_Avoid_: stage 1, base stage

### On the node

**Daemon**:
The part of the snapshotter that serves one image. It runs inside the snapshotter's process.
_Avoid_: nydusd, for the in-process part

**Daemon record**:
The file that keeps what is needed to bring a daemon back after a restart.
_Avoid_: status record, instance record

**Stage**:
The directory of one daemon that holds its bootstrap and cache files. It can outlive the daemon.
_Avoid_: work dir; "stage" for a step of the conversion

**Node view**:
A bootstrap that the node builds from an image's own one. It has the same file tree, laid out for the kernel mount and for sharing page cache between images.
_Avoid_: view, local bootstrap

## How the terms relate

- The format (**RAFS**, **legacy RAFS** or **chunk-group format**) and the place of the file data (**repacked data** or **original-layer data**) are two separate questions. Only RAFS can have original-layer data.
- An image has one **bootstrap** and one or more **blobs**. A blob consists of **chunks**.
- A **sidecar** adds a bootstrap and **zran indexes** to an original image. The image's layers stay its blobs.
- Each daemon has one **cache file** per blob, with a **chunk map** and usually a **blob meta** beside it.
- A **fill** makes chunks **ready**. Its data comes from a **lender** or the **backend**.
- A read (**on-demand fill**) or a **warm-up** starts a fill. On FUSE, **prefetch** does too.
- A **zran index** is the blob in the image or sidecar. The **blob meta** is the copy the cache keeps.
