// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "RNBGUCore",
  platforms: [.macOS(.v12)],
  targets: [
    .target(
      name: "RNBGUCore",
      path: ".",
      exclude: ["Tests", "RNBackgroundUpload.swift", "RNFileUploader.h", "RNFileUploader.mm",
                "RNBGUCatchException.h", "RNBGUCatchException.m", ".gitignore"],
      sources: [
        "BodyStaging.swift",
        "ChunkedCoordinator.swift",
        "ChunkedEngine.swift",
        "ChunkedManifestV9.swift",
        "DiagnosticLog.swift",
        "EnqueueParser.swift",
        "EventJournal.swift",
        "Events.swift",
        "FileIO.swift",
        "JSONText.swift",
        "LegacyImport.swift",
        "ProgressThrottle.swift",
        "QueueCoordinator.swift",
        "QueueCoordinator+Enqueue.swift",
        "QueueCoordinator+Outcomes.swift",
        "QueueCoordinator+Reconcile.swift",
        "QueueCoordinator+Simple.swift",
        "QueueEntry.swift",
        "QueueSettings.swift",
        "QueueStore.swift",
        "RequestIndex.swift",
        "RetryClassifier.swift",
        "Signpost.swift",
        "TaskMap.swift",
        "Transport.swift",
        "UploadOutcome.swift",
      ]),
    .testTarget(name: "RNBGUCoreTests", dependencies: ["RNBGUCore"], path: "Tests"),
  ]
)
