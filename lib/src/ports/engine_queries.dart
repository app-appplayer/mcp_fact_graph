/// Public names for the engine's storage query types.
///
/// `storage_port.dart` declares `FactQuery`, `ClaimQuery`, `EntityQuery`,
/// `PatternQuery` and `RunQuery`, whose names `mcp_bundle` also uses for its
/// port-level descriptors. The package barrel hides the engine types under
/// those names so a package that re-exports both barrels compiles, and
/// exports these aliases instead. An alias constructs the type like the
/// class itself, `const` included.
library;

import 'storage_port.dart';

/// The query `FactGraphService.queryFacts` and `FactStoragePort.queryFacts`
/// take: workspace, type, status, dates, entities, evidence, terms, order,
/// paging, `asOf` and `includeRetracted`.
typedef EngineFactQuery = FactQuery;

/// The query `ClaimStoragePort.queryClaims` takes.
typedef EngineClaimQuery = ClaimQuery;

/// The query `EntityStoragePort.queryEntities` takes.
typedef EngineEntityQuery = EntityQuery;

/// The query `PatternStoragePort.queryPatterns` takes.
typedef EnginePatternQuery = PatternQuery;

/// The query `RunStoragePort.queryRuns` takes.
typedef EngineRunQuery = RunQuery;
