# Nearby

A mobile web app for deciding where a group eats. Swipe on dishes, vote with friends, and see a live ranking of what the group agrees on.

**Live demo:** https://reliable-narwhal-135c6f.netlify.app/ *(replace with the URL of the deployed v2 once it's up)*

## What's in this repo

| File | Purpose |
|---|---|
| `schema.sql` | PostgreSQL schema: 11 tables in 3NF, indexes, row-level security policies, RPC functions, scoreboard view |
| `seed.sql` | 28 dishes / restaurants loaded into the reference tables |
| `queries.sql` | Scoreboard query, `EXPLAIN ANALYZE` template, two analysis queries |
| `test_rls.sql` | Permission tests (run on a scratch Postgres) |
| `bench_synthetic.sql` | Synthetic-load benchmark (scratch database only) |
| `nearby-prototype-v2.html` | Single-file front end (vanilla JS + supabase-js) |

## Stack

- Front end: single HTML file, vanilla JavaScript, deployed on Netlify
- Back end: Supabase (PostgreSQL 17), anonymous auth, Realtime on the `votes` table

## Data model

```mermaid
erDiagram
    categories   ||--o{ spots : classifies
    cuisines     ||--o{ spots : describes
    restaurants  ||--o{ spots : serves
    neighborhoods ||--o{ restaurants : contains

    profiles ||--o{ groups : creates
    profiles ||--o{ group_members : is
    groups   ||--o{ group_members : has
    groups   ||--o{ vote_sessions : runs
    profiles ||--o{ vote_sessions : starts
    vote_sessions ||--o{ session_options : offers
    spots    ||--o{ session_options : "appears in"
    session_options ||--o{ votes : receives
    profiles ||--o{ votes : casts

    categories {
        smallint id PK
        text slug
        text label
    }
    cuisines {
        smallint id PK
        text name
    }
    neighborhoods {
        smallint id PK
        text name
    }
    restaurants {
        int id PK
        text name
        smallint neighborhood_id FK
        numeric distance_mi
        smallint price_tier
    }
    spots {
        int id PK
        int restaurant_id FK
        text dish
        smallint cuisine_id FK
        smallint category_id FK
    }
    profiles {
        uuid id PK
        text display_name
    }
    groups {
        uuid id PK
        text name
        text invite_code
        uuid created_by FK
    }
    group_members {
        uuid group_id PK
        uuid user_id PK
        timestamptz joined_at
    }
    vote_sessions {
        uuid id PK
        uuid group_id FK
        uuid created_by FK
        text status
    }
    session_options {
        uuid session_id PK
        int spot_id PK
    }
    votes {
        uuid session_id PK
        uuid user_id PK
        int spot_id PK
        smallint value
    }
```

## Design notes

- **3NF:** cuisine, category and neighborhood are lookup tables, so no dish or restaurant attribute is repeated across rows.
- **One vote per person per option:** `votes` has the composite key `(session_id, user_id, spot_id)`, and a composite foreign key to `session_options` so nobody can vote on a spot outside the session.
- **Ranking with window functions:** the `session_scoreboard` view uses `rank() over (...)` for the order and `avg() over (partition by session_id)` for the session baseline. It is `security_invoker`, so row-level security still applies.
- **Covering index:** `votes_session_spot_idx (session_id, spot_id) include (value)` lets the scoreboard aggregate without reading the table.
- **Security:** row-level security on every user table. Helper checks live in a `private` schema. Only four RPCs (`create_group`, `join_group`, `start_session`, `close_session`) run as `SECURITY DEFINER`, and each checks `auth.uid()` itself.
- **Real-time:** the front end subscribes to `postgres_changes` on `votes`, so the ranking updates on every member's screen.

## Testing

- `test_rls.sql` checks that non-members can't read groups or votes, nobody can vote as someone else, only the creator can close a session, and a closed session accepts no votes.
- The same checks were run inside a rolled-back transaction on the live project.

## Known limits

- Restaurant distances are static numbers from the prototype, not computed from the user's location.
- Anonymous sign-in is on, so CAPTCHA would be needed before a public launch.
- The dataset is 28 dishes. No performance figures are claimed at that size.

## Run it yourself

1. Create a Supabase project and enable anonymous sign-ins (Authentication → Sign In / Providers).
2. Run `schema.sql`, then `seed.sql`, in the SQL editor.
3. Put your project URL and publishable key in `nearby-prototype-v2.html`.
4. Open the file, or deploy it to any static host.
