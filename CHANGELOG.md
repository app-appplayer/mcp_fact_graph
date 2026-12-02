## [0.3.2] - 2026-12-02

### Changed
- `mcp_bundle` floor raised to `^0.4.16` (expression integer literals are integers).

## [0.3.1] - 2026-12-02

### Fixed
- `PolicyFunctionRegistry.invoke` awaits the function result inside its `try`, so a failing function falls back to its `fallback` as documented instead of throwing past it.

### Changed
- README links to samples, lessons and the magazine.

## [0.3.0] - 2026-11-04 - Entity links on facts, multilingual search, indexed reads

### Breaking (seventh pass: the package ships mechanisms, the host supplies judgement)
- `ResponsePolicy()` lists no words: `opinionMarkers`, `negationMarkers`, `contradictionPairs` and `negationPrefixes` are empty by default, so the opinion, negation and word-opposite checks are off until a host supplies its language and domain. `ResponsePolicy.multilingual()` is the former default set (English, Korean, Japanese, Chinese markers; English and Korean opposite pairs; `un`/`non`) a host opts into; the lists are also public constants. A host that relied on the default markers passes `responsePolicy: const ResponsePolicy.multilingual()`.
- `FactGraphService` and `FactGraphRuntime` require no minimum fields by default (`minimumFields` defaults to `{}`); the ledger-and-schedule set is `FactGraphService.starterMinimumFields` (`defaultMinimumFields` stays as a deprecated alias). A host that relied on the check passes it.
- `computeView` computes only the `basic` view unless the host registers computers; the `expense` and `schedule` computers are `starterViewComputers` (`defaultViewComputers` stays as a deprecated alias of starter + basic). A host that used those views passes `viewComputers: starterViewComputers`.
- The response gate's number rule: a fact contradicts a claim only when the two state different numbers (each states a number the other does not); a fact that merely says less (an approval that names the date but not the amount) neither supports nor contradicts (it was a contradiction, so a claim backed by a second fact failed).
- A claim one fact supports and another contradicts is `conflicting` with `metadata['disputed']`, a warning issue, and the answer follows `ResponsePolicy.onDisagreement` (`needsReview` by default, `fail` to keep the earlier verdict).
- A claim's anchoring words leave out the workspace's common words (`ResponsePolicy.commonTermShare` 0.5, `commonTermMinFacts` 10, the context builder's count): a short claim that shares only `KRW` with a fact is not about that fact and is not contradicted by it (`Spend: 727,800 KRW` against the budget decision was `conflicting`). A fact must cover half of them and two when the claim has two or more (`remaining budget` against `budget` is not the same thing); two texts that each name an identifier and share none (invoice 8 against invoice 7) are about different things; a claim with no anchoring word is contradicted by nothing; and a contradiction resting on shared words alone yields to a fact that supports the claim with every number it states (`pilot project budget: 5,000,000 KRW` is about the budget decision, not about a travel line tagged `(pilot project)`), while one anchored by a shared identifier stands as a dispute.
- Numbers are compared by kind (`TextTerms.numbersByKind`): a calendar date or clock time is one value (`2026-11-05`, not `2026`, `11` and `5`), an amount is a number next to a currency word or sign, the rest are identifiers and counts. Two texts state different numbers only within a kind, so an approval that names a date no longer contradicts an expense that names an amount, and only an identifier (`TextTerms.labelledIdentifiers`: a code of letters and digits such as `IV-9001` or `T-77`, or a number of four or more digits that is not a year; never a date, an amount or a bare value such as `invoice 7` or `at 10`) anchors a claim to a fact or tells two things apart. A stored ISO timestamp (`2026-11-03T00:00:00.000Z`) is read as a date and, unless midnight, a time; a date without a year is the same day as a full date with that month and day (`Nov 3` or `11-03` against `2026-11-03`), and a range of days (`Nov 3–4`, `11-03~11-04`, and the CJK month and day markers around `3~4`) is the same day as any day in it (`TextTerms.sameDay`); clock times are a kind of their own, and so are ratios (`14.6%`: a figure worked out from the values, which does not block support and contradicts only a ratio the fact says). A bare number is a value like an amount (`(620,000)` in a sentence about expenses is the `-620000 KRW` a fact states), and a number with thousands separators is never an identifier. Only the numbers a fact *says* contradict: its words (the summary and the sentences among its data fields, such as a confirmed statement's `text`) plus the dates, times, amounts and ratios of its data fields; a bare number held only in a numeric field or a token (a quantity in minor units, a sequence, a counter, an entry id) confirms a claim but contradicts none. A sentence composed from several facts (three expense lines in one line of a report) is supported by them together when they each hold one of its numbers and one of its words and together cover every number it states. Headings of the answer's layout (`## Finance`, `**Finance**`, `**Corrections:**`) are not claims. A magnitude letter is read (`10M KRW` is `10,000,000 KRW`); a currency word is not an anchoring word; and the facts compared are those the engine knew at `asOf` (`FactQuery.asOf`), so a fact superseded by a correction no longer supports or contradicts a claim.
- `validate(excludeFactTypes:)` and `ResponsePolicy.excludeFactTypes`: fact types the gate does not compare claims with (a host's record types, the list it gives the context builder's `excludeFactTypes`).
- The context builder drops common query words: a word in `commonTermShare` (50%) or more of the workspace's facts is not a query term once the workspace holds `commonTermMinFacts` (10) facts, counted from the store's `FactTermFrequency` (a store without it is read through once, so the terms are the same). Common words are dropped only while a word that tells the facts apart remains; a query made of common words only keeps them. A fact that shared only such a word with the query no longer "touches" it; the bundle for a long question in a large workspace changes.

### Added (eighth pass: qualitative words in value space)
- Scales (`Scale`, `ScaleBand`, `MeasuredValue`, `factValuesOf`): a host's knowledge of which words name which value ranges on a dimension, per language and resolution level. The package ships the format and no scale. A fact keeps its words and carries values beside them in `payload['values'][<dimension>]` (point or range, unit, `scaleId`, `label`).
- `ScaleReader.read` (words of the given scales found in a text, deterministic, the narrowest band wins), `ScaleExpression.describe` (the word for a value in a reader's language at a resolution), `scaleLabelsView` (a view computer that speaks each fact's values), `ScalePort` with `InMemoryScales` (a skill's definitions), `FactScalePort` (the workspace's `scale` facts) and `CompositeScalePort` (merged by `scaleId`).
- `ResponseValidationService(scales:, language:)`: a claim's qualitative words and a fact's values are compared in value space — overlapping ranges in one unit agree and anchor the claim like a shared number, disjoint ranges contradict (`color: crimson / 197.0 deg`), different units decide nothing; a coarse word that contains the fact's exact value is the same fact; only a fact that agrees on every dimension a claim measures can support it (a fact silent on the colour does not, even when it shares the claim's number). Without a scales port the gate is unchanged. `FactGraphRuntime.inMemory` / `fromStorages` take `responseScales` and `responseLanguage` and hand them to the gate they build.

### Changed (eighth pass: who a text is about)
- The response gate reads who a claim and a fact are about. `ResponseValidationService(entities:)` (the runtime passes its own entity store) names each fact's linked entities by their canonical name and aliases; a claim names an entity when its text holds one of those names, and names the people it addresses when the host passes `validate(addressees:)` and the claim holds one of `ResponsePolicy.addresseeWords` (`multilingual()` lists second-person words for four languages). A claim and a fact that each name entities and share none are about different things: the fact neither supports nor contradicts the claim (`Jun paid the November dues` was supported by Ryu's payment; `you paid your dues`, asked by Ryu, was contradicted by Jun's arrears). A shared entity anchors support. `ValidationReadScope.entities` reads a shared workspace's names from its own store. Without an entity store, or when either side names no known entity, nothing changes.

### Changed (eighth pass: years, tables, clauses)
- A year standing alone (`In 2026, ran 6 km`) is a date, the whole year (`TextTerms.sameDay` reads it as any day of that year): a fact of 2026-01-11 that says `Ran 6 km` supports the claim, and facts of other days stating other distances no longer contradict it (the year was a bare number, so no fact covered the claim and two others "differed").
- The header row and separator line of a Markdown table are not claims; the rows with values are.
- A count reads within its clause: `For this reply only, the Acme pilot price is 12M KRW …` no longer counts "the only … price" across the comma (it was supported by the 10M fact).
- A sentence composed from several facts needs them to hold `ResponsePolicy.minComposedOverlap` (0.5) of its non-number words; a sentence with a part no fact holds (a trip beside two runs) stays unverified.
- A list item that names a field (`- Status: Unpaid`) under a heading (`**Invoice IV-9001**`) is checked with the heading's words in front, and the facts the heading names are read for it; the claim keeps its own words.
- "Only" before one word that is not a common word (`the only invoice`) counts the facts holding it: one supports the claim; more decide nothing (it never contradicts, as one word may name many things).

### Added (eighth pass: scales at ingestion)
- `EvidencePortAdapter` and `LlmEvidencePort` implement `bundle.ScaleAwareEvidencePort`: `extractFragmentsOnScales(content, mimeType, scales)` fills each fragment's `values` with what `ScaleReader` reads in its words (`ScaleReader.valuesJson`, `ScaleReader.withValues`). `LlmEvidencePort` also lists every scale's dimension and band labels to the model, which may choose one label of a dimension the reader found nothing for ("the colour of a summer sky" → `sky blue`, `chosenBy: model`); a label not on the scale is dropped and the engine's reading wins. The fallback reads values too.
- `mcp_bundle` `^0.4.14` (the scale-aware port, `EvidenceFragment.values`).

### Added (eighth pass: counts)
- A claim that states how many of a thing the record holds is checked by counting: `ResponsePolicy.countWords` (number words), `onlyMarkers` ("only", "sole" and their Korean, Japanese and Chinese words) and digits name the count; the thing is the longest run of two or more words after it that facts of the scope hold together (a word also in the forms `ResponsePolicy.termForms` gives, `TextTerms.withEnglishSingulars` in `multilingual()`). The same number of facts supports the claim (`That's the only unpaid invoice` beside one unpaid invoice); another number contradicts it (`2 facts say unpaid invoices, not 1`). "Only" without a number states one, and only for a thing named in the form written. A one-word thing, a thing no fact holds, and a count before a word some fact puts any number in front of (a unit: `5 km`, `within three years` beside facts of three and five years) decide nothing; a number keeps its separators, so a part of `727,800` is never a count.

### Added (eighth pass: calculations and rewrite requests)
- `validate(calculations:)` with `ClaimCalculation{value, formula, factIds}`: a figure the answer worked out is checked as arithmetic. `CalculationChecker` evaluates the formula (`+ - * /`, parentheses), requires every operand to be a value of a cited fact (read by id from the scope, confirmed, known at `asOf`) or one of `ResponsePolicy.calculationConstants` (default `100`), and the result to equal the stated value at its written precision. A verified calculation supports the claim with the cited facts (`metadata['calculations']`); a failed one contradicts it with the reason (`5000000 - 727800 = 4272200, not 4332000`). The validation counts `verifiedCalculations` / `failedCalculations`.
- `ResponsePolicy.requireCalculations` (off by default): a claim about a recorded thing that states a value no fact and no verified calculation holds, beside a value a fact holds, is `conflicting` (`12000000 is in no fact and no calculation`).
- Rewrite requests: a claim the gate could not stand behind carries `metadata['nearestFactIds']` (up to three facts sharing two or more of its anchoring words); `rewriteRequestsOf(validation)` lists each flagged claim with its status, reason and the facts to restate it from (the contradicting facts of a conflict). The restate-and-validate rounds and their budget are the host's.

### Added (seventh pass)
- `FactTermFrequency.termDocumentCounts` (optional store capability; the in-memory store and the checking wrapper have it; `checkStorageConformance` reports it), `ContextBuilder` / `ContextService` / `FactGraphRuntime` `queryTermExpander` (a host language rule such as `TextTerms.withEnglishSingulars`, also applied by `searchFacts`), `tokenEstimator` (the host's count for its model), `commonTermShare`, `commonTermMinFacts`; `FactGraphRuntime.inMemory` takes `minimumFields`, `viewComputers`, `relevanceScorer` and the new parameters.
- `AliasEntityResolver(nameNormalizer:)` and `AliasLearning(nameNormalizer:)`: the host's normal form of a name; the package's English rules (titles, legal suffixes) apply without one.
- `ResponseValidationService.validate(readFrom:)` with `ValidationReadScope` (a store, a workspace in it, optionally some fact types): the check reads the same scope the answer was composed from — the answering workspace plus the workspaces shared into it and above it — so one validation covers every claim of an answer drawn from several workspaces, common words are counted over the whole scope, and the claims are recorded in the answering workspace. `commonTermsOf` / `commonTermsAcross` / `termDocumentCountsOf` are public (`common_terms.dart`).
- `ResponsePolicy.multilingual`, `DisagreementPolicy`, `FactGraphService.starterMinimumFields`, `starterViewComputers`, `basicViewComputers`, `TextTerms.withEnglishSingulars`, `TextTerms.sameDay`; `NumberKinds` has `ratios`.

### Breaking (behaviour of the same call)
- Tool inputs and outputs follow specification 04 (and the topic specifications). Inputs: `evidence.add` takes `sourceType` (required), `content` or `contentRef`, `timestamp`, `extractedFragments`, `metadata`; `candidate.create` takes `fragmentIds` and `fields` (no `evidenceId` needed); `candidate.merge` adds fragments and fields to one candidate (`absorbedId` still folds a candidate in); `candidate.split` takes `strategy` (`byDate`, `byType`, `manual`) and `splitConfig`; `candidate.confirm` takes `overrides` and `classifications`; `fact.correct` takes `corrections` and writes the corrected fact (it no longer takes `newFactId`); `entity.upsert` requires `type` and `canonicalName`; `entity.link` requires `role`; `response.validate` takes `response`, `bundleId`, `strictMode`, `extractClaims`; `claim.extract` takes `extractionMode`, `claimTypes`, `context`, `linkToGraph`, `asOf`; `context.build` takes `filters`, `budget` (`maxNodes`, `maxTokens`, `maxSentences`), `includeSummaries`, `includeOpenQuestions`; `summary.get` / `summary.refresh` take `scope`; `pattern.upsert` requires `scope` and `features`; `pattern.mine`, `pattern.list`, `skill.define`, `skill.run`, `skill.list`, `rubric.define`, `rubric.evaluate`, `rubric.list`, `policy.list`, `view.get`, `view.refresh`, `learning.stats` and `automation.upsert` take the specified arguments. Outputs carry the specified keys (`evidenceId`, `candidateId`, `fieldBag`, `items`/`total`/`hasMore`, `statistics`, `reproducibility`, ...); the earlier keys stay where they do not clash.
- Tool errors use the specified codes: `NOT_FOUND`, `CANDIDATE_NOT_READY`, `CANDIDATE_ALREADY_CONFIRMED`, `VALIDATION_FAILED`, `ALREADY_SUPERSEDED`, `ARCHIVED_FACT`.
- `candidate.confirm` called on a candidate that is already confirmed returns `CANDIDATE_ALREADY_CONFIRMED` (the service call `FactGraphService.confirmCandidate` still returns the first result).
- `IngestionInput.capturedAt` sets `Evidence.createdAt`; `DeletionReason.invalid` also withdraws captured evidence (through quarantine to rejection).
- Writes are checked against the integrity rules by default (`FactGraphRuntime.fromStorages(integrity: IntegrityConfig(...))`: entity rules `strict`, reference rules `warn`). A write that breaks a rule throws `IntegrityViolationError`; pass `IntegrityMode.warn` or `disabled`, or `disabledRules`, to relax it. The engine's own flows comply: `transitionCandidate` leaves `ready` resolved (or refuses while links are unconfirmed), and `confirmCandidate` writes the candidate before its fact (a crash between the two is repaired by the next confirm).
- `FactGraphStorages` also has `factClusters`. `InMemoryStorageContainer` implements `GovernanceStorages` and `LlmReductionStorages` as well; a host adds them to use evidence governance or the model-reduction services.
- `Relation` has a `workspaceId` field (the `attributes['workspaceId']` workaround is gone); `View` has `createdAt`; `GenerationContext.inputFactIds` and `RunOutput.modifiedFactIds` replace the old names (the old getters stay, deprecated).
- `ContextService.buildContext` runs the specified algorithm: target estimation, k-hop expansion, composite scoring, summaries first, budget cut. Bundles now carry `evidenceRefs`, `openQuestions`, `asOf` and `policyVersion`, and `asOf` means what the engine knew at that time.
- Tool list results (`evidence.search`, `candidate.list`, `entity.search`, `policy.list`, `skill.list`, `rubric.list`, `pattern.list`) return `{items, total, hasMore, pagination}` (they returned `{<name>s, count}`), with offset or cursor pagination and the errors `LIMIT_EXCEEDED`, `OFFSET_TOO_LARGE`, `INVALID_CURSOR`, `CURSOR_EXPIRED`. `context.build` returns `{bundleId, bundle, metadata}`; `context.format` returns `{formattedContext, tokenCount}`.
- `SystemClock` is `WallClock` (the old name collided with `mcp_profile` in packages that export both).
- `FactGraphStorages` gained `classifications`, `automations`, `edges` and `profiles`: a host that implements the interface adds them (extend `InMemoryStorageContainer` to get them). The model-reduction stores are a separate interface, `LlmReductionStorages`, so they are optional.
- `SkillOpsService.evaluate` is deterministic (FR-SKILL-004). It no longer asks a model: a dimension is scored from the caller's `params['measurements']`, a registered `meters[measurementMethod]`, or the boolean rule; a dimension nothing can measure scores 0 (it scored a constant 0.5, or the model's answer). `asOf` and `policyVersion` are parameters (they were the clock and `'1.0.0'`); the idempotency key is a SHA-256 of rubric, version, `asOf`, policy version and input, and a repeated evaluation returns the stored run; findings cite the input facts and views. The `llm` constructor parameter is deprecated and unused.
- `InMemoryPolicyStorage` keeps every version of a policy (it kept one per id, so a new version replaced the old one); `getPolicy(id)` returns the highest version, `getActivePolicyForScope` the active one in force now. `FactGraphStorages` has a new member, `policies`.
- The five status enums above gained members: an exhaustive `switch` over `EvidenceStatus`, `FragmentStatus`, `FactStatus`, `ClaimStatus` or `EvaluationStatus` needs the new cases. Stored values are unchanged.
- `InMemoryEvidenceStorage.saveFragments` replaces a fragment saved again with the same id (it added a second copy).
- `SkillOpsService.registerSkill` registers a `draft` skill (it registered `active`); pass `status:` for a skill that is already vetted. `Skill.isAvailable` is true for `published` as well as `active`.
- `EntitiesPort.linkEntity` stores a `proposed` relation (it stored `confirmed`). Confirm it with `FactGraphService.confirmRelation`; a reader that kept only `confirmed` relations no longer sees a link until it is confirmed.
- `ContextService.buildContext` / `ContextBundlePort.buildContextBundle` return only the requested workspace's facts, ordered by relevance to the query (they returned the first 100 confirmed facts of every workspace).
- Retrieval scores every fact of the workspace and understands Korean, Japanese and Chinese; a query that scored 0 before can now return passages, and the result no longer depends on how many facts were stored before the matching one.
- Confirming a candidate writes the fact with `entityRefs` filled (it was always empty) and marks the candidate's links `confirmed`.
- `EntitiesPort.mergeEntities` also re-points the absorbed entity's facts and relations.
- `confirmCandidate` throws `CandidateIncompleteError` when the candidate lacks a field its object type requires (`appointment`: `startAt`; `expense`: `date`, `amount`; `shipment`: `partner`, `sku`, `qty`; `action_item`: `description`; `decision`: `summary`). `FactGraphService(minimumFields: const {})` switches the check off; a type that is not listed has no requirement.
- Evidence is immutable: saving an existing Evidence with another `content`, `contentHash`, `createdAt` or source `uri` / `capturedAt` throws `StateError` (status, fragment list and metadata may still change).
- `Evidence.contentHash` is SHA-256 (hex) of the UTF-8 content; it was the 32-bit `String.hashCode`, which differs between runs and platforms and collides easily.
- `computeView` takes the workspace's facts only (it included every workspace's) and computes by view type: `expense` (count, total, per category and day, facts without a numeric amount) and `schedule` (appointments in start order); other types keep the basic counts.
- `SkillOpsService.executeSkill` returned `{'result': 'executed'}` with `success: true` without running anything. It runs the `SkillDispatcher` passed to the service; without one, or when it throws, the result is `success: false` with the reason.

### Fixed
- A candidate never recorded the evidence its fragments came from, so every confirmed fact had an empty `evidenceRefs`. `createCandidate` now fills `evidenceIds` from the fragments and starts the audit trail; `confirmCandidate` and `rejectCandidate` add their entries.
- Confirming a candidate wrote the fact with empty `entityRefs` and resolved the entity afterwards, so no fact reached its entity. The entities are settled first and the fact is written once, with `entityRefs` holding every `Candidate.links` entity and the entity resolved from the `name` / `entity` field; the candidate's links become `confirmed`.
- Retrieval split text on `[^a-z0-9]`, so a Korean, Japanese or Chinese query had no terms and scored 0 against every fact, and it looked at only the first `limit * 4` stored facts. Retrieval and context selection now share `TextTerms` (lower-cased words; Han, Hiragana, Katakana and Hangul runs as character bigrams) and score every fact of the workspace.
- `ContextService.buildContext` ignored `workspaceId` and `query` and returned the first 100 confirmed facts of all workspaces. It now takes the workspace's confirmed facts, ordered by relevance to the query and then newest first, and the token budget cuts the list.
- `EntityStoragePort.getRelated` always returned an empty list; the in-memory store now answers from its relation storage. Partial name search (`findByName`, `queryEntities(namePattern)`) also matches aliases.
- `EntitiesPort.mergeEntities` moved only the entity; the absorbed entity's facts (`entityRefs`) and relations (both ends) now move to the surviving entity. `EntitiesPort.linkEntity` stores a `proposed` relation instead of a `confirmed` one.
- The in-memory fact store left stale index entries when a fact was re-saved with other `entityRefs`.

### Breaking (fifth pass)
- A context bundle holds the facts the query touches (words, graph, or a host `relevanceScorer`), filled to `minFacts` (5) from the best of the rest; before, every confirmed fact competed for the budget.
- A pattern's `status` is checked on write (PT-6); a fact without a minimum payload warns (FT-5); a candidate `objectType` must be registered (CA-2).
- `summary.refresh` goes through the lifecycle and chooses incremental, full, merge or extend.

### Added (fifth pass: requirements audit)
- Integrity rules CL-V2, SK-3, XL-4, RB-5, ER-2, ER-3, SN-3, XL-5 and `verify` checks DT-1..4.
- `repository_queries.dart`: the query methods of the storage specification as extensions per port.
- `RuleFragmentExtractor` (dates, times, amounts, quantities, counterparties; default), `proposeCandidates` / `inferObjectType`, candidate ids from `evidence.add` and `fragment.extract`.
- Image metadata (`imageFactsOf`) and `author` on ingestion; `FactEdge.createdAt/updatedAt`; `ClassificationService.isUnclassified`.
- `ContextService.regenerate`, `SummaryRefreshService.refreshNow`; `FactGraphRuntime.fromStorages(llm:, relevanceScorer:)`.
- `PatternMiningTrigger` (daily, 100 facts, 50 classifications); mining metadata on mined patterns.
- `ProfileService.bindSkill(relation:)` with `appliesTo`, `derivedFrom`, `overrides`.
- `UnresolvedEdge`, `ProfileApplicationRecord` and `ProfileOutcome` convert to and from JSON, so a host can persist the edge and profile stores.
- `EvidenceAuditRecord` converts to and from JSON, and the hash chain verifies the same after the round trip.
- `ResponseValidationStoragePort` (the in-memory `ResponseValidationStore` implements it) and `ResponseValidationStorages`: a host that implements the group beside `FactGraphStorages` keeps response validations in its own storage; without it they stay in memory. `InMemoryStorageContainer` implements it.

### Changed (sixth pass: every read asks an index)
- The response gate finds a contradiction stated by a word, not only by a number: a fact about the same thing as the claim (half of the claim's words, or a shared number such as an invoice id plus one other word) that states the opposite side of a `ResponsePolicy.contradictionPairs` pair (`paid`/`unpaid`, `open`/`closed`, `approved`/`rejected`, and the Korean pairs for payment, completion and approval, ...), of a `negationPrefixes` pair (`un`/`non` + word against the word), or of a word under a negation marker (`not paid` against `paid`) makes the claim `conflicting`; such a fact never supports the claim. Before, `Invoice IV-9001 is paid.` was `supported` by the fact `Invoice IV-9001 ... is unpaid`, and a longer restatement was `speculation`. A host lists its own pairs; an empty list switches the word check off.
- `RetrievalPortAdapter.queryKnowledge` reads the facts that share a term with the query (`FactQuery.anyTerms`) and takes the score from the term index (`FactGraphService.countSharedTerms`), not the whole workspace: with a positive `minScore` only such a fact can pass, so the passages are the same; with `minScore <= 0` the workspace is still read. The fact text scored and returned is `factSearchText` (summary and payload values, as DDD 10 states); payload keys, which the earlier text included, no longer count as words. Equal scores order by newest recorded, then id.
- `ResponseValidationService.validate` reads the facts that share a term with any claim (or the bundle's facts by id with `onlyFactIds`), not the workspace; the verdicts are the same. Numbers are compared in one spelling (`TextTerms.numbersOf`: `08` is `8`, `1,000` is `1000`), so a claim restating a fact's date with a leading zero is no longer a conflict. The anchored rule (`minAnchoredOverlap`) applies only when the claim and the fact agree on negation (`ResponsePolicy.negationMarkers`, defaults for four languages); the 60% rule is unchanged.
- `FactGraphService.searchFacts` takes the shared-term counts from the term index (`countSharedTerms`) and analyses no fact text when the store has one.
- `ContextBuilder`: a filter on exactly one fact type is asked of the store when filling up to `minFacts`; tokens are estimated by `TextTerms.estimateTokens` (a Han, Hiragana, Katakana or Hangul character is one token, four characters of any other script are; the earlier estimate counted every character as a quarter token and let Korean, Japanese and Chinese bundles run past the budget).
- `EntityMentionIndex` and `findEntitiesMentionedIn` stop at word boundaries where the name's script has them: `lee` is no longer mentioned in `fleet`, `Al` not in `always`; a Hangul, kana or Han name is still found inside a longer run (a name followed by a particle).
- `ClaimValidationQueue` reads claims by status (`pending`, `deferred`) instead of every claim of the workspace; `EvidenceGovernance` and `SummaryRefreshService.cascadeFromSource('evidence')` read the facts citing the evidence (`FactQuery.evidenceIds`); `PatternMiningTrigger.due` reads the newest `factThreshold` facts; the `claim.extract` tool links against the entities named in the text and the facts sharing a word with it; `candidate.create` / `candidate.merge` find fragments by id (`FragmentLookup`).
- `InMemoryEdgeStorage` indexes edges by source, target and workspace; `InMemoryRelationStorage` indexes relations by entity; `InMemoryFactStorage` indexes facts by evidence; `InMemoryEvidenceStorage` finds a fragment by id. The edge triggers, which ask for the edges of a node on every write, and the k-hop walk no longer scan.
- `ValidatingStorages` reads a record once per write (it read it twice: for the rules and for the change hook) and reports entity writes to the change hook only when a `changeRecorder` is given.
- `mergeEntities`, `correctFact` and `applyFactCorrection` are atomic like the candidate changes (NFR-REL-001): a second call on the same entity or fact waits, a step that fails restores the entities, facts and relations already written, and an `atomicRunner` wraps the whole change.

### Changed (dependency)
- `mcp_bundle` floor `^0.4.13`, `crypto` `^3.0.8` (the current releases).

### Added (sixth pass)
- `EvidenceService.adoptEvidence(evidence, fragments:)`: takes in evidence a pipeline outside the package produced (for example `mcp_ingest`), with the audit chain entry and the `extractedFrom` edges that `ingestEvidence` / `extractFragments` make; a fragment of another evidence or workspace is refused.
- `EngineFactQuery`, `EngineClaimQuery`, `EngineEntityQuery`, `EnginePatternQuery`, `EngineRunQuery`: the engine's storage query types, public through the barrel under these aliases (their own names stay hidden because `mcp_bundle` uses them too). A host names the argument of `FactGraphService.queryFacts` and of the `*StoragePort` read methods it implements without a `src` import; `EngineFactQuery(includeRetracted: true)` reads retracted facts.
- `FactQuery.evidenceIds`; `FragmentLookup` / `findFragmentById`; `FactGraphService.countSharedTerms`; `TextTerms.estimateTokens`, `numbersOf`, `normalizeNumber`, `isCjk`, `isLetterOrDigit`; `nameOccursIn`, `mentionBoundaryHolds`; `ResponsePolicy.negationMarkers`; `ConformanceReport.capabilities` (which optional indexes and narrowings a host store has; none is required); `ValidatingStorages(captureEntityChanges:)`.

### Changed (fifth pass: indexed context selection)
- `ContextBuilder.build` no longer reads the workspace through. Targets come from the name index (`EntityMentionIndex`, `findEntitiesMentionedIn`), the facts of the targets and of the entities reached by the walk from `FactQuery.entityIds`, the facts the query matches by words from `FactQuery.anyTerms`, the filling up to `minFacts` from `FactQuery.newestFirst` with `limit` (`createdAt` descending, then id: the most recently recorded facts that pass the filters, the same whether or not the store can narrow; before, the best-ranked of all others), and the open questions from the open and qualifying candidates (`CandidateQuery.statuses`) and the claims in conflict (`ClaimQuery.verificationStatus`). The cost follows the size of the answer.
- A host `relevanceScorer` ranks the facts found by graph and words plus the `scorerWindow` (200) most recently recorded ones, not every fact of the workspace.
- `prioritize` reads the facts of the given entities (and their neighbours) only.

### Added (fifth pass: indexed context selection)
- `FactGraphRuntime.fromStorages` and `FactGraphRuntime.inMemory` take `responsePolicy:` (a `ResponsePolicy`; default unchanged) so a host can list its `opinionMarkers` and set `minAnchoredOverlap`.
- `FactGraphService.searchFacts(workspaceId, query, limit, asOf)`: ranked, read-only fact search (most shared terms first, then newest). It stores nothing, unlike `ContextService.buildContext`, which records a reproducible bundle.
- `FactQuery.anyTerms`, `FactQuery.newestFirst`, `CandidateQuery.statuses`; `EntityMentionIndex` / `findEntitiesMentionedIn`; `factSearchText`. A store that ignores `anyTerms` still gives the same bundle (the builder scores what it receives); a store must honour `newestFirst` and `statuses` (`checkStorageConformance` checks them).
- `InMemoryFactStorage` keeps a term index and a per-workspace log; `InMemoryEntityStorage` a mention index; `InMemoryCandidateStorage` a (workspace, status) index; `InMemoryContextStorage` a claim status index.
- `FactTermIndex.countSharedTerms`: how many query terms each fact has, from the term index. The builder takes the word overlap from it and analyses no fact text; a store without it (or a wrapper over one, which answers null) is analysed fact by fact with the same result. With every fact sharing a common word with the query, 60000 facts build in about 100 ms (about 380 ms before).
- `ContextFilters.excludeFactTypes` and `ContextFilters.include` (a host test of a fact, for example an agent's read scope): a refused fact is dropped before the budget is spent.

### Fixed (fifth pass)
- `ResponseValidationService` marked sentences that state nothing (an introduction ending with a colon, a question) `[unverified]`. They are not claims now: not saved, not marked. A hedge phrase belongs in `ResponsePolicy.opinionMarkers`.
- `ResponseValidationService` marked accurate Korean, Japanese and Chinese restatements `[unverified]`: the 60% word share fell below the line when a reworded sentence added word pieces the fact lacks. A claim whose every number a fact states, and which shares a word with it, is now supported at `ResponsePolicy.minAnchoredOverlap` (default 0.4); claims without numbers keep `minSupportOverlap`. Conflicting and unsupported claims are judged as before.
- `InMemoryChangeLog.subscribe`: cancelling a subscription left its controller registered, so every later publish went to a dead listener. The cancel now removes it.
- The standard-port adapters (`ClaimsPort`, `EntitiesPort`, `RunsPort`, `PatternsPort`) passed `limit` to the store before a filter they apply afterwards (`entityId`, `propertyFilters`, `producerKind`, `type` / `entityId` / `minFrequency`), so a limited query could miss matches that came later in the store. The limit is now applied after the filter.
- Unreachable defensive code was removed: duplicate lifecycle-state checks, the `ClaimType` / `ClaimStatus` fallbacks of the claims adapter, and an unknown-step-type branch of the workflow executor that validation already rules out. The line coverage of `lib/` is 100%.

### Added (fourth pass: topic-specification tools and the edge triggers)
- The additional tools of specification 15 take and return their specified shapes: `summary.cascade` (by source: evidence, fact or summary, with depth, dry run and a tree), `claim.dispute` (dispute id, merge of a repeated dispute, recommended action), `claim.priority` (factors, queue position, queue statistics), `pattern.deprecate` (replacement, effective date, skill migration), `skill.test` (test cases, diff, coverage, mock ports, nothing recorded), `rubric.explain` (structured explanation, evaluation explanation, `en`/`ko`), `signal.collect` (reads the stored signals; every `response.validate` now leaves one per claim), `feedback.trigger` (proposes by default, applies with `autoApply`, `requiresApproval`), `view.reproduce`, `context.reproduce` (built from a query and budget, with hashes and snapshot id), `queue.stats` (per queue, with history), `health.check` (per component, alerts).
- Output keys of the earlier tools follow specification 04 (`evidence.get` metadata, `candidate.reject`, `relation.confirm`, `classification.*`, `policy.activate`, `automation.rundue`, `learning.record`).
- The edge triggers of specification 06 now fire on the engine's writes (they existed but nothing called them): a written fact makes `supports` and `relatesTo` edges (a repeated pair gains weight), a correction `supersedes`, an archived fact marks its edges stale, summaries, views, context bundles, reports, classifications, evaluations and completed skill runs get their `derivedFrom` / `dependsOn` edges, a merge redirects edges, a rejected claim loses its `supports` edges, a contradiction adds a `contradicts` edge and its settlement deletes it.

### Added (third pass: the topic specifications and the storage contract)
- Policy appendices: custom functions (`PolicyFunctionRegistry`), version compatibility, migration and rollback (`PolicyService.migrate/rollback`), inheritance (`extends`, `$super`), a policy test framework with rule and branch coverage (`PolicyService.runTests`), policies generated from patterns.
- Skill runs are recorded: `SkillRunService` (steps, quality gates at step boundaries with `block` / `warn` / `log`, checkpoints, `failureHandler`, blocked-run resolution, statistics), `SkillRunStoragePort`, `SkillRunStorages`; skill bundle export (`SkillPromotionService.exportBundle`).
- Tools from the topic specifications: `fragment.add`, `learning.rules`, `evidence.correct/supersede/verify/audit/delete`, `claim.validate/status/link`, `validation.resolve/stats`, `summary.expire/status`, `pattern.score`, `profile.create/promote/get/list/apply/outcome`, `skill.export`, `workflow.execute/status`.
- Tool workflows (`ToolWorkflowExecutor`): sequence, parallel (`all`/`any`/`n_of_m`, merge strategies), conditional, loop, subworkflow, retry with backoff, fallback, compensation, dry run, async runs, traces; the two built-in patterns.
- Storage contract: batch execution with the four failure policies (`BatchExecutor`, `BatchOperations`), soft delete / archive / anonymize / legal hold and the compliance delete flow (`ComplianceDeleteService`, `AnonymizationService`, `InMemoryArchiveRepository`), change data capture (`ChangeEvent`, `CDCPublisher`, `CDCSubscriber`, `InMemoryChangeLog`, outbox, `ChangeRecorder`; `FactGraphRuntime.fromStorages(changeRecorder:)` records every write), migrations (`MigrationRunner`).
- `TextClaimExtractor` (rule, model and hybrid claim extraction); `ClaimValidationQueue.resolveDispute/statusOf/report/detectAndDispute`; `PatternConfidenceResult.level/suggestedActions`; alias learning on candidate confirmation; `FactGraphService.applyFactCorrection/addToCandidate`; `ProfileEntity.toJson/fromJson`.

### Added (second pass: conformance to the design)
- Integrity enforcement: entity validators for every entity type, reference checks, `IntegrityGate`, `ValidatingStorages` decorators, `IntegrityService.verify/audit(autoRepair:)` over the same rules, edge cycle detection.
- `ContextBuilder` (`findTargets`, `expand`, `build`, `prioritize`) and `ContextService.reproduceContext`; `FactGraphService.computeView(asOf:)` and `reproduceView`.
- `StateTimeoutSweeper.sweep(workspaceId, now:, dryRun:)` executes the `StateTimeout`s of the state machines.
- Evidence governance: hash-chained `AuditChain`, `EvidenceGovernance` (correct, supersede, archive, anonymize, legal hold, access and transfer requests).
- `ClockPort` / `IdPort` (`WallClock`, `ManualClock`, `ProcessIdPort`, `SequentialIdPort`) injected into the core services for deterministic runs.
- `SummaryRefreshService.cascadeStale`, `ClaimValidationQueue.peek`, `ClaimSignalStoragePort` with an in-memory store, `explainRubric`, `SkillOpsService.testSkill`.
- Tools: pagination on the list tools; `context.build` inputs (`maxNodes`, `asOf`, `policyVersion`, `seedEntityIds`, `filters`, `expansion`); `context.format` formats; and `context.prioritize`, `summary.cascade`, `claim.dispute`, `claim.priority`, `pattern.deprecate`, `skill.test`, `rubric.explain`, `signal.collect`, `pattern.mine` (from signals), `feedback.trigger`, `view.reproduce`, `context.reproduce`, `queue.stats`, `health.check`.
- Storage contract: `StorageException` with `NotFoundException`, `DuplicateException`, `TransactionException`, `NotInitializedException`, `ConstraintException`; `checkStorageConformance(storages)` for host adapters.

### Added
- Atomic candidate changes (NFR-REL-001): `confirmCandidate`, `mergeCandidates` and `splitCandidate` run one at a time per candidate, undo their own writes when a step throws, and take an optional `atomicRunner` (`AtomicRunner`, also on `FactGraphRuntime.fromStorages`) to run inside the host storage's transaction. Confirming an already confirmed candidate returns its first result instead of writing a second fact (it wrote one more fact per call, and a failure after the fact was saved left a fact behind that a retry duplicated); confirming a rejected, merged or orphaned candidate throws `StateError`.
- `FactClusterService` (FR-GRAPH-004): `merge` / `split` / `archive` with primary selection, merged payload, audit trail and `Fact.factClusterId` back-references; `representatives`. `FactGraphStorages.factClusters` (new member). The in-memory cluster storage now records which cluster a fact belongs to (`getClusterForFact` returned null for every fact).
- `ResponseValidationService` (FR-CTX-003): claim extraction, evidence check against confirmed facts, number-conflict check, output policy and a sanitized answer with inline notes; tools `factgraph.response.validate` and `factgraph.claim.extract` run on it (they needed a claim verifier before, which the default runtime lacks).
- Edge constraints and cycle detection (integrity schema §5): `EdgeTriggerService.link` refuses ends a type does not allow (`EdgeConstraintError`, GE rules, when the node kinds are given) and edges that close a cycle in `supersedes`, `derivedFrom`, `dependsOn` or `partOf` (CY-1..CY-4); `wouldCreateCycle`. A contradiction is one `bidirectional` edge.
- L2/L3 bridge: `extractClaimSignal`, claim feature vectors, `dbscan`, `minePatterns` (window, minimum signals, contradiction rate, duplicates); `PatternToClassificationFeedback`, `detectSystematicErrors`, `SkillSummaryFeedback` (confirmation, correction, insight, drift, relevance), `assessPatternStaleness`, `PatternCleanup` with default expiration policies.
- `ProfileService` and `ProfileStoragePort`: profiles as L3 entities (`ProfileEntity`) with promotion from patterns, lifecycle, application records and a learning loop over outcomes. `FactGraphStorages.profiles` (new member).
- Model-call reduction: `RuleExtractor`, `ClassifierMemoryService`, `DisambiguationService`, `LlmCallLogger` (`track`, `usage`), `IdempotencyService`; stores through `LlmReductionStorages`. `ContextHasher.hash` is now SHA-256 (it was `String.hashCode`, which is not stable between runs).
- `FactGraphToolkit`: the tool surface of the specification as named tools with JSON schemas, callable with a map of arguments, errors as data, idempotency keys; `describe()` for registering with an MCP server. `FactGraphRuntime` now exposes `evidenceService`, `contextService`, `skillOpsService`, `relationStorage`, `skillOpsStorage`, `contextStorage` and the new services.
- `AliasEntityResolver` (entity alias resolution): exact, normalized, fuzzy (Jaro-Winkler), phonetic (Soundex, persons) and optional semantic layers, context boosts and penalties, auto-link at 0.90; implements `EntityResolutionPort`. `AliasLearning` adds aliases with conflict handling and confirmation counts. Normalization keeps letters of every script. `ExactNameEntityResolver` stays the default.
- `EdgeTriggerService` and `EdgeStoragePort` (edge creation triggers): ingest-time hooks for supports, extractedFrom, derivedFrom, dependsOn, supersedes, contradicts and relatesTo; co-occurrence weights; invalidation (stale, delete, redirect on entity merge); query-time `considerEdge` with an unresolved queue (`reconsider`, `decide`); `expand`. `FactGraphStorages.edges` (new member: hosts that implement the interface add it), `FactGraphRuntime.edgeTriggerService`.
- `SkillPromotionService` (skill promotion workflow): `confirmPattern` with review queue, `createSkillFromPattern` / `codifyPattern`, generated rubric, `activateSkill` / `publishSkill` against explicit criteria (`activationCriteria`, `publishCriteria`), `nextSkillVersion`, `processEvaluation` feedback to the source pattern, `analyzeSkillRuns`, `suggestSkillUpdates`. `FactGraphRuntime.skillPromotionService`.
- `ReportService` (FR-VIEW-002): reports and exports from views as artifacts. Figures come only from the views; markdown, html, json and csv renderers are deterministic; an optional narrator adds a separate narrative section; the same inputs return the same artifact (`queryHash`); `reproduce` re-renders from the recorded inputs; retention and `cleanupExpired`; `ArtifactContentStore` for content. `FactGraphRuntime.reportService`.
- `SummaryRefreshService` (summary refresh policy): staleness by source change and time to live, refresh priority, a persisted queue (enqueue, dequeue with concurrency, complete, fail with backoff to `refreshFail`, reclaim timed-out tasks, retry/archive), `selectRefreshStrategy`, and cascade to dependent summaries. `FactGraphRuntime.summaryRefreshService`.
- Claim validation priority: `ClaimPriorityCalculator` (risk, impact, urgency, confidence gap, source; domain and dynamic weights; buckets), `selectMethods`, `aggregateResults`, `detectContradictions`, `resolveContradiction`, and `ClaimValidationQueue` (enqueue, dequeue, complete, defer, dispute, settle, escalateOverdue, stats) kept in the claim itself over the claim lifecycle. `FactGraphRuntime.claimValidationQueue`.
- `IntegrityService.verify(workspaceId, {rules})` (integrity schema): read-time check of stored data returning an `IntegrityReport` of violations by rule id (EV-2/3, FR-1/2, CA-1/3, FT-1/2/3/6, RE-1..6, SN-1/2/4, PT-1..5); `FactGraphRuntime.integrityService`.
- Evidence immutability tiers (policy 11): `ImmutabilityViolationError` names the violated fields; tier 0 now also covers capture time, type and capturer, and tier 1 lists (`corrections`, `stateHistory`, `annotations`) only grow. `evidenceViolations(existing, updated)` for hosts with their own storage.
- `ClassificationService` (FR-CLASS-001): propose, confirm, reclassify with a history that keeps the replaced classification and points the new one at it, `current`, `history`, taxonomies, and the integrity rules CL-1..CL-5 (`ClassificationError`).
- `AutomationService` (FR-AUTO-001): `upsert`, `due`, `claimRun` (one run per occurrence, claims serialised), `complete` / `fail` / `skip`, `runDue` (with executor, dry run, retries with fixed or exponential backoff); `CronSchedule` (lists, ranges, steps, day-of-week 0/7, UTC or fixed-offset zones). `FactGraphRuntime.classificationService` / `automationService`; `FactGraphStorages.classifications` / `automations`.
- `PolicyService` (policy specification): versioned policies with a lifecycle (`policyLifecycle`: draft, pending, active, suspended, deprecated, expired, archived), `validate`, `activate`, `policyAt` (the version in force at an instant), and `evaluate` (applicable policies by entity type, scope and filter; rules in priority order with `when` / `then` / `otherwise` over the `mcp_bundle` expression language; `firstMatch` / `allMatch` / `priorityMerge`; `reject`, `defer`, `skip`; expression-error handling; the actions to carry out and an audit record; dry run). `FactPolicy` gains `name`, `entityType`, `filter`, `status`, `conflictResolution`, `onExpressionError`, `metadata`; `PolicyRule` gains `name`, `enabled`, `actions`, `otherwise`; `PolicyQuery` gains `policyId`, `entityType`, `status`, `asOf`; `FactGraphRuntime.policyService`; `FactGraphStorages.policies`.
- Lifecycles: `StateMachineDefinition` and the ten state machines of the state machine reference (`lifecycles`: evidence, fragment, candidate, fact, summary, claim, pattern, skill, evaluation run, profile) with their transitions, guards, actions and timeouts; `FactGraphService.transitionCandidate`, `SkillOpsService.transitionPattern` / `transitionSkill`, `ContextService.transitionSummary` refuse what a lifecycle does not allow (`InvalidTransitionError`) and keep the history. `Skill.metadata`. `EvidenceStatus`, `FragmentStatus`, `FactStatus`, `ClaimStatus` and `EvaluationStatus` gain the specified lifecycle states (`captured`, `verified`, `quarantine`, `rejected`, `deprecated`, `superseded`; `extracted`, `incorporated`; `created`, `active`, `stale`, `disputed`, `corrected`, `deprecated`, `superseded`; `extracted`, `validated`, `rejected`, `deferred`, `disputed`, `resolved`, `patternInput`; `pending`, `timeout`, `aborted`) with every older value kept and read as the state it stands for (`legacyStates`); `EvidenceService.transitionEvidence` / `transitionFragment`, `FactGraphService.transitionFact`, `ContextService.transitionClaim`, `SkillOpsService.transitionEvaluationRun`.
- `PatternConfidenceCalculator` (five weighted components, decay and diversity factors, action thresholds, claim-signal effect) with `PatternConfidenceConfig`; `Pattern.contradictionCount`, `reviewCount`, `approvalCount`; `SkillOpsService.recalculatePattern`, `applyClaimSignal`, `patternActions`.
- `FactGraphService.findSimilarCandidates` with the replaceable `CandidateMatcher` (default `LexicalCandidateMatcher`: multilingual terms, Dice coefficient, differing numbers never alike), `addFactSupport`, `addCandidateSupport`, `correctFact`, `linkEntities`. A minimum-field requirement written `a|b` is met by either field; `decision` accepts `summary` or `text`.
- `FactGraphService.appendFragments`, `mergeCandidates` (candidates of different object types never merge) and `splitCandidate`, each recorded in the candidate's audit trail; `FactGraphService.defaultMinimumFields`, `CandidateIncompleteError`.
- `ViewComputer`, `defaultViewComputers`, `FactGraphService(viewComputers:)`; `SkillDispatcher`, `SkillOpsService(dispatcher:)`.
- `FactGraphStorages` and `FactGraphRuntime.fromStorages`: the runtime over a host's own storages (`InMemoryStorageContainer` implements the interface); `IngestionInput` is exported.
- `FactGraphService.resolveOrCreateEntity`, `mergeEntities`, `confirmRelation`, and `getRelatedEntities(confirmedOnly:)`; the service takes an optional `relationStorage`.
- `ExactNameEntityResolver`, a resolver without an LLM (exact name or alias, normalised); `EntityResolutionInput.workspaceId`; the resolver contract types are exported. `FactGraphRuntime.inMemory(entityResolver:)`.
- `EntityNameIndex` and `findEntitiesByExactName`: exact lookup through a name index in constant time for stores that offer one (the in-memory store does), a scan for the rest. `EntityStoragePort` is unchanged.
- `FactGraphRuntime.factGraphService` and `evidenceStorage`.
- `TextTerms`.

### Changed
- In-memory fact queries by workspace, fact type or entity use indexes; result order and point-in-time semantics are unchanged.
- Documentation: `IndexPortAdapter` is a registry of declared indexes (it never stored anything), there is no `EntityService`, and candidate links are `Candidate.links`.

## [0.2.5] - 2026-11-01 - LLM evidence extraction no longer truncates

### Fixed
- `LlmEvidencePort` sent no `maxTokens`, so a provider's default output limit (1024 for some) cut the reply and extraction silently fell back to the rule-based port. It now asks for `maxOutputTokens` (default 8192); a reply cut at the limit (`finishReason` `length` or `max_tokens`) falls back with that reason through `onFallback`. Input longer than `maxChunkChars` (default 3000) is split into pieces, each piece is extracted on its own, and the fragments are merged with offsets in the whole text; one failed piece falls back for the whole input.

### Added
- `LlmEvidencePort` constructor arguments `maxOutputTokens` and `maxChunkChars`.

## [0.2.4] - 2026-10-30 - Attribution, retraction, point-in-time queries, LLM evidence extraction, unique ids

### Added
- `Fact.actor`, `Fact.retractedAt`, `Fact.retractedBy` (optional, omitted from JSON when null) and `Fact.isRetracted`. A retracted fact keeps its evidence and candidate links and its stored `status`; `FactStatus` is unchanged.
- `FactGraphService.retractFact(factId, {retractedBy, at})` withdraws a fact without deleting it; `confirmCandidate(..., {actor})` records who confirmed.
- `FactQuery.asOf` returns the facts as they stood at an instant (created by then, not retracted by then, not superseded by then). Without `asOf`, retracted facts are left out unless `includeRetracted: true`. `InMemoryFactStorage` implements the rule; a storage that subclasses it inherits it.

- `LlmEvidencePort` (`bundle.EvidencePort`): an injected `LlmPort` splits raw text into evidence units with `kind` (`decision|task|question|state|fact|insight`), `verbatim`, `emphasis`, `confidence` and `entityHints`. A `verbatim` claim is kept only when the words are in the source, and the position is taken from the source. When the call fails or the reply is unreadable it falls back to `EvidencePortAdapter` and reports the reason through `onFallback`. Needs the `EvidenceFragment` fields added in `mcp_bundle` 0.4.12.

### Fixed
- Ids made in the same clock tick repeated, so a store replaced the earlier candidate, fact or evidence without an error (a batch of three candidates left two). All services and port adapters now draw ids from one process-wide generator, `<prefix>_<microseconds>_<sequence>`; the `cand_`/`fact_`/`ev_` prefixes are unchanged.
- `FactsPortAdapter.queryFacts` ignored `mcp_bundle`'s `FactQuery.asOf`; it now passes it through.
- `ConsistencyChecker` and `PatternMiner` skip retracted facts like archived ones.

## [0.2.3] - 2026-06-30 - Storage-port injection seam for persistence

### Added
- The `*StoragePort` interfaces are now re-exported from the public barrel (`mcp_fact_graph.dart`). They were the injection seam of the primary `FactGraphRuntime(...)` constructor all along — exporting them lets a host supply persistent (disk-backed) storage implementations instead of the default in-memory stack, without path-importing `src/`.
- The in-memory storage stack (`InMemory*Storage` + `InMemoryStorageContainer`) is re-exported as the subclassing base for out-of-package persistence adapters: a persistent port can `extends InMemory*Storage`, override only the mutating methods to flush to disk, and reuse all query/index logic unchanged.

### Notes
- Backward-compatible, additive only — no behavioral or signature changes to existing types. Consumers on `^0.2.2` resolve `0.2.3` with no constraint changes.
- The five `*Query` value types whose names also exist in `mcp_bundle` (`ClaimQuery`, `EntityQuery`, `FactQuery`, `PatternQuery`, `RunQuery`) are intentionally hidden from the barrel to avoid ambiguous-export errors in consumers that depend on both packages (e.g. `mcp_knowledge`). They remain reachable by path-importing `src/ports/storage_port.dart`.

## [0.2.2] - 2026-05-23 - mcp_bundle 0.4.0 cascade

### Changed (cascade)
- `mcp_bundle` caret bumped from `^0.3.1` to `^0.4.0`. mcp_fact_graph does not touch `UiSection.pages` directly, so this release is a caret-only cascade. Consumers should bump to `^0.2.2`.

## [0.2.1] - 2026-05-04 - Microsecond consistency overlap

### Fixed
- `ConsistencyChecker._periodsOverlap` now flags overlap iff two facts share the same `occurredAt` instant to the microsecond. Previously the helper reduced both timestamps to calendar-day precision, which caused every same-day, same `(entity, factType)` record to be reported as a triple-mismatch conflict regardless of the actual time gap. Point-in-time lifecycle records (e.g., `agent.fork.assigned` mirrors emitted by host runtimes) can now be ingested with `enableConsistencyCheck: true` without spurious conflicts.

### Dependencies
- `mcp_bundle: ^0.3.1` — additive; no behavioral change for existing call sites.

---

## [0.2.0] - 2026-04-28 - Standard Ports & Domain Expansion

### Added
- Standard port adapters under `src/adapters/` implementing `mcp_bundle` Contract Layer (capability-named ports).
- `UnifiedStoragePort` consolidating per-domain storage.
- L1 FactGraph domain entities — artifact, automation, classification, fact_cluster, fact_policy, relation, run, skill_run.
- LLM-call-reduction domain entities — extraction rules / validators, classifier memory, disambiguation decisions, LLM call log, idempotency records.
- Claim signal entity bridging L2 ContextOps and L3 SkillOps.
- Response validation entity.

### Changed
- Domain entities reorganized into the 4-layer (L0 Evidence, L1 FactGraph, L2 ContextOps, L3 SkillOps) architecture.
- New dependency: `mcp_bundle ^0.3.0`.

### Removed
- Legacy per-domain `EvidencePort` and `event` entity — replaced by Contract Layer ports and `UnifiedStoragePort`.

---

## [0.1.1] - Dependency Update

### Changed
- Updated `mcp_bundle` dependency to ^0.2.1 for Contract Layer compatibility

---

## [0.1.0] - Initial Release

### Added

#### Core Features
- **Temporal Knowledge Graph**
  - `Fact` model with domain, category, value, and temporal scope
  - `Evidence` model for source data with confidence scores
  - `Candidate` model for pending facts awaiting confirmation
  - `Claim` model for skill execution assertions

- **Fact Graph Service**
  - `FactGraphService` as the main entry point
  - Evidence ingestion and processing
  - Candidate creation and confirmation workflow
  - Fact querying with domain, entity, and temporal filters

- **Context Bundles**
  - `ContextBundle` for complete entity context retrieval
  - Facts, summaries, and recent claims aggregation
  - Optimized for LLM consumption

- **Port-Based Architecture**
  - `FactStoragePort` for fact persistence
  - `EvidenceStoragePort` for evidence storage
  - `CandidateStoragePort` for candidate management
  - `EntityStoragePort` for entity data
  - `EventStoragePort` for event sourcing
  - `ViewStoragePort` for materialized views

- **In-Memory Implementations**
  - Complete in-memory storage implementations for testing
  - Thread-safe operations with proper isolation

### Storage Ports
- `FactStoragePort` - CRUD operations for facts
- `EvidenceStoragePort` - Evidence management
- `CandidateStoragePort` - Candidate lifecycle
- `EntityStoragePort` - Entity metadata
- `EventStoragePort` - Event sourcing support
- `ViewStoragePort` - Materialized views

### Data Models
- `Fact` - Confirmed knowledge with temporal validity
- `Evidence` - Source data with metadata
- `Candidate` - Pending facts with confidence
- `Claim` - Skill execution assertions
- `Entity` - Entity metadata and summaries
- `ContextBundle` - Aggregated entity context

---

## Support and Contributing

- [Report Issues](https://github.com/app-appplayer/mcp_fact_graph/issues)
- [Join Discussions](https://github.com/app-appplayer/mcp_fact_graph/discussions)
- [Read Documentation](https://github.com/app-appplayer/mcp_fact_graph/wiki)
- [Support Development](https://www.patreon.com/mcpdevstudio)
