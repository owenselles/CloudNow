# Steam covers for Boosteroid Install & Play

**Use the Steam store link already in the installed library to request a Steam Library Capsule.** The 600 × 900 image fits CloudNow’s 2:3 cards. Keep the title and Install & Play badge visible while the image loads and whenever the match or download fails. Ordinary Boosteroid cards keep their current artwork.

Research checked on 22 December 2026. The Boosteroid evidence comes from an offline catalog sample. The live Steam checks used independent public examples. No account data was sent to Steam.

## Match the right edition

The [installed-library sample](account-library-session.md#installed-library-and-tv-display) contained 12 rows. All 10 Steam rows, including both `underEula` rows, had a `stores.steam` URL with a numeric AppID. Three also listed another retailer. The platform response identified Steam as ID 6. Every Steam AppID differed from its Boosteroid launch ID. This is one account sample, so the field must remain optional.

Synthetic example using a public Steam AppID and a fictional Boosteroid ID

```json
{"id":73,"name":"Fixture Game","underEula":true,"platform":[6],"stores":{"steam":"https://store.steampowered.com/app/620"}}
```

1. In [BoosteroidGame](../../CloudNow/Boosteroid/BoosteroidAPI.swift), read the named `steam` entry. Accept only HTTPS on exactly `store.steampowered.com` with no credentials or custom port and a positive decimal AppID after `/app/`. Allow a trailing slash or title slug. Discard query and fragment. Skip bundles, packages and conflicting store editions. A platform ID alone cannot identify a game.
2. Keep `73` for selection, Play and recovery. Use `620` only for artwork. A missing link should leave the title card intact. A title search risks mixing editions. The [detail model](api-wire-models.md) also declares `applicationLink`, but its contents were unverified and the sample needed no detail requests.
3. [BoosteroidServiceView](../../CloudNow/UI/BoosteroidServiceView.swift) currently passes `nil` for every Install & Play poster. Both sampled entries contained icon and banner URLs, but the sample lacked the image bodies. Their presence does not establish that they depict the game. Resolve visible cards asynchronously via the existing `onItemVisible` hook. Keep artwork state separate from game identity.

## Fetch the current Steam image

[Valve documents the Library Capsule](https://partner.steamgames.com/doc/store/assets/libraryassets?l=english) as the vertical library image. The following [store browse method](https://github.com/SteamDatabase/Protobufs/blob/master/webui/service_storebrowse.proto) and [asset fields](https://github.com/SteamDatabase/Protobufs/blob/master/webui/common.proto) worked without a Steam login or API key. Treat this as observed behavior. Valve’s [Web API overview](https://partner.steamgames.com/doc/webapi_overview) does not promise stability for this specific method.

```sh
curl -fsSG 'https://api.steampowered.com/IStoreBrowseService/GetItems/v1/' \
  --data-urlencode 'input_json={"ids":[{"appid":620},{"appid":2623190}],"context":{"language":"english","country_code":"US"},"data_request":{"include_assets":true}}'
```

Batch distinct visible AppIDs. For each requested app in `response.store_items`, match by ID and require `success == 1`. A mixed batch returned HTTP 200 even though one unknown ID had no assets. Use the actual store language and country context when available.

Replace the literal `${FILENAME}` in `assets.asset_url_format` with the **entire** `assets.library_capsule_2x` value, falling back to `assets.library_capsule`. Append the resulting relative path and query to `https://shared.steamstatic.com/store_item_assets/`. Preserve any hash directory and `?t=` version. Validate the final HTTPS host and `/store_item_assets/steam/apps/<appid>/` prefix, including after redirects. A future detail background can use `library_hero` from the same response, with its own path.

### Results from six public Steam games

All six regular capsules were 300 × 450 JPEGs. All six `_2x` capsules were 600 × 900 JPEGs weighing 145–198 kB each. The filename alone can be misleading.

| Steam games and AppIDs | Returned `_2x` path pattern | Result of guessing the older `library_600x900.jpg` path without a hash |
|---|---|---|
| Portal 2 (620), Elden Ring (1245620), Black Myth: Wukong (2358720) | `library_600x900_2x.jpg` | Steam still supplied the unversioned filename for the small image |
| Oblivion Remastered (2623190) | `<hash>/library_600x900_2x.jpg` | HTTP 404 |
| Battlefield 6 (2807960) | `<hash>/library_capsule_2x.jpg` | HTTP 200, but only a 1,655-byte grayscale JPEG |
| Cyberpunk 2077 (1091500) | `<hash>/library_capsule_2x.jpg` | Different image last modified in 2022. The current path returned a 2025 asset |

The Steam Store [appdetails response for Portal 2](https://store.steampowered.com/api/appdetails?appids=620&cc=us&l=english) and the [Oblivion response](https://store.steampowered.com/api/appdetails?appids=2623190&cc=us&l=english) contained store header and capsule fields but lacked the vertical library capsule. Avoid cropping a wide header into the portrait slot.

## Cache on Apple TV

| Layer | Proposed behavior |
|---|---|
| Lookup | Coalesce lookups by AppID, language and country in memory. Respect metadata freshness (observed `max-age=120`) and refresh on the next relevant library load. Avoid polling while scrolling. Keep missing results briefly. Back off on transient errors and honor `Retry-After`. |
| Image bytes | Use a separate cookie-free session with a bounded [URLCache](https://developer.apple.com/documentation/foundation/urlcache) and HTTP cache policy. Start with 32 MiB of purgeable disk space, roughly 160–220 measured full-size covers before overhead. Key by the complete versioned URL. The CDN sent `public, max-age=315360000` and ETags. An `If-None-Match` check on Oblivion returned HTTP 304 with zero body bytes. Refreshing the metadata discovers new URLs. |
| Decoded images | Reuse [ArtworkImagePipeline](../../CloudNow/UI/HeroArtPrefetcher.swift) for request sharing, downsampling to 640 pixels and memory eviction. Give public Steam images their own network policy. Boosteroid’s existing `.ephemeral` path disables URL caching, while `.shared` uses `.returnCacheDataElseLoad`. Preserve the private path for provider images. |
| Cleanup | Cancel pending work and discard account associations on sign-out or account changes. Wire the new dedicated cache into [AppDataManager](../../CloudNow/AppDataManager.swift) for Boosteroid and app-wide cache clears. Handle tvOS evicting files between launches. |

Steam can see the requested AppIDs and the device IP address. Send only the public AppIDs and store context for lookup. Keep Boosteroid headers, cookies, account identifiers and raw store URLs out of both requests and logs. Update the [privacy disclosure](../../privacy.html) before enabling this route. Review [Valve’s Web API terms](https://steamcommunity.com/dev/apiterms) and publisher artwork rights before release. HTTP caching headers describe reuse by clients and do not establish redistribution rights.

## Other sources

| Source | Fit for CloudNow |
|---|---|
| [IGDB](https://api-docs.igdb.com/#external-game) | Match a Steam external game UID to a game and its cover. The [FAQ](https://api-docs.igdb.com/#faq) explicitly allows local data caching. Twitch client credentials need a backend, and monetized use involves a partnership and attribution. Consider this if other storefronts need coverage too. |
| [SteamGridDB](https://www.steamgriddb.com/api/v2#/grids/getgridsbyplatformid) | `GET /grids/steam/{appid}` supports static 600 × 900 community grids. Requires a bearer key and content filtering. The [general terms](https://www.steamgriddb.com/terms) restrict automated use and redistribution. Confirm API-specific permissions for a distributed client before considering it. |

For a first release, measure missing links, missing capsules and download failures separately using aggregate counts. Add a second source only if the observed gaps justify it. Neither alternative was queried with credentials.
