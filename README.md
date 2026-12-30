# DOOM — Faction Auction

Live English-language tournament auction with 18 factions, shared Supabase state, two selections per player and a 100 Doom budget per player.

## Organizer
1. Open the GitHub Pages site and select **Admin**.
2. Enter the private organizer password (not in this repository).
3. Edit faction names and upload their logos under **Faction names & logos**.
4. Create each player and privately send the generated personal link. Anyone with a link can act as that player; a replacement link invalidates the old one.
5. Share the public site URL without a player fragment for viewing.
6. Lock the auction when every player has exactly two uncontested choices.

## Rules
* Available = no claimants; Claimed = one claimant; Contested = multiple claimants.
* Up to two factions can be claimed at once. A zero-Doom claim can be removed. Any positive bid is binding, even if a rival departs.
* A new bid must exceed the player's old bid and the leading rival bid. The total committed Doom cannot exceed the budget.
* If binding bids cause a deadlock, the organizer can explicitly reset a claim as an exception. Agree before use: this cancels that bid as well.
* Public viewers can read names, claims and bids only. Player links are bearer secrets, not conventional accounts.
* The board refreshes every five seconds when visible. The server validates every change.

## Deployment
The files in this repository are intended for GitHub Pages, from the main branch root. The live configuration contains only a public browser API key. Never commit a private organizer password or service-role key. The database is in a separate Supabase project. The database schema template has a placeholder for the initial organizer password's hash, not the live hash or password.

The application is intended for a small, trusted, non-monetary tournament. A free-tier database may pause if unused; the organizer can restore it via the Supabase dashboard. Do not reuse this as a high-value auction without stronger authentication and additional abuse controls.
