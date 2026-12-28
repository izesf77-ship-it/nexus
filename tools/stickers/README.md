# Nexus sticker catalog v1

The two pinned inventories (Google Drive IDs 19Kh1cuMPINv2AEvHGssoP3Y5ugRbgGYI and 1KFnVLYHc29M2kwzAJD42COSWBOMX0mcB) cover 31 archives. Keep the originals and their licenses offline. Review new rights and checksums before adding a source. The importer is deliberately specific to the reviewed release. No uploads from users enter this pipeline.

## Build and stage

Use an isolated offline workspace, Python 3.11+, Pillow 13.0.0, rlottie-python 1.3.8, playwright with Chromium, lottie-web 5.13.0, psycopg[binary] 3.3.11. Install trusted dependencies before importing. Set CHROMIUM to the Chromium executable and LOTTIE_PLAYER to the absolute path of lottie-web/build/player/lottie_light_canvas.min.js. Place the two JSON files as cat0.json and cat1.json in input/ with the archives named by Drive ID plus .zip. Use a fresh output directory. Review attribution and provenance with the manifest. Re-encoding with another runtime may change its digest.

    python3 tools/stickers/test_import.py
    python3 tools/stickers/import_catalog.py input out --version 1
    sha256sum out/catalog.json
    python3 tools/stickers/publish.py out --approved-sha256 "$REVIEWED_DIGEST"

The distributed v1 catalog digest is 89504f9208381d2e70e068c282abd4ec57263ec6fece73687d36a6b7aef9b0d0. In staging, configure NEXUS_DATABASE_URL for a disposable database on schema 25. Apply goose migrations through 0026 before publishing. The operator must back up the target before rollout. Keep existing API settings and overlays (including FCM). There is no client publication endpoint.

    goose -dir migrations postgres "$NEXUS_DATABASE_URL" up
    python3 tools/stickers/publish.py out --approved-sha256 "$REVIEWED_DIGEST" --apply
    NEXUS_TEST_PUBLISHED_STICKERS=1 go test ./internal/mvp -run '^TestStickerPublishedCatalog$'

The last command requires a separate NEXUS_TEST_DATABASE_URL pointing at the seeded disposable database. Never run the test suite against live data. The importer uses one transaction with a lock, deduplicates by digest and rejects revision rollback. For content updates republish a higher version. For API rollback keep schema 26 and data. Down drops public data and refuses to discard nonempty private libraries. Retain the credits and provenance alongside redistributed assets.

## HTTP and interoperability

* GET /v1/stickers/catalog returns version and ordered packs. Each pack has id, title, description, author, license, licenseUrl, attribution, source, category, version, cover (item ID), count and ordered stickers. Each item has id, packId, format (png/webp), width, height, sha256, preview (PNG digest), emoji and keywords arrays.
* GET /v1/stickers/assets/{lowercase SHA256} returns JSON with base64 data. Both public reads accept If-None-Match and return 304. Public CDN caches can store immutable assets. Clients verify digests and decode limits. Fetching an asset may expose a digest, IP address and timing. Do not fetch a selected sticker on receipt based on an untrusted message.
* GET /v1/stickers/library and PUT at the same path require a device session. Body and response contain revision and base64 blob. Empty state has revision 0. PUT compares the expected revision, increments and echoes, or returns 409. Reload and merge on conflict. No plaintext fallback. Blob is a random 12-byte nonce followed by ChaCha20-Poly1305 ciphertext and tag under the account sticker sync key. AAD is UTF-8 nexus-sticker-library-v1| followed by the user ID. JSON plaintext contains installed, favorites and order arrays. Recents stay local.
* Private sets stay on the encrypted sticker-packs API. Public sends use the existing encrypted media PNG and an MLS-protected v1 builtIn reference with the pack ID, revision and singleton stickerIDs list. Compatible clients can upgrade a matching authenticated preview locally. This is capability detection from the decoder and cache, without a new peer handshake. Older clients see PNG. No remote GIF provider. Lottie/TGS conversion runs only for reviewed offline assets. No raw scripts or external animation URLs are sent.
