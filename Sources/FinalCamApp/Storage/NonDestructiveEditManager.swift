import Foundation
import FinalCamCore

/// Manages undo/redo, reset-to-original, and persistent edit recipe updates across app restarts.
@MainActor
public final class NonDestructiveEditManager: ObservableObject {
    @Published public var record: FinalCamAssetRecord
    @Published public var draftRecipe: EditRecipe

    private let assetManager: PhotoAssetManager

    public init(record: FinalCamAssetRecord, assetManager: PhotoAssetManager? = nil) {
        self.record = record
        self.draftRecipe = record.currentRecipe
        self.assetManager = assetManager ?? .shared
    }

    public var canUndo: Bool { record.editHistory.canUndo }
    public var canRedo: Bool { record.editHistory.canRedo }

    public func commit(label: String, renderedPreviewData: Data?) throws {
        record.editHistory.commit(label: label, recipe: draftRecipe)
        draftRecipe = record.currentRecipe
        try assetManager.updateRecord(record, renderedPreviewData: renderedPreviewData)
    }

    public func undo(renderedPreviewData: Data? = nil) throws {
        draftRecipe = record.editHistory.undo()
        try assetManager.updateRecord(record, renderedPreviewData: renderedPreviewData)
    }

    public func redo(renderedPreviewData: Data? = nil) throws {
        draftRecipe = record.editHistory.redo()
        try assetManager.updateRecord(record, renderedPreviewData: renderedPreviewData)
    }

    public func resetToOriginal(renderedPreviewData: Data? = nil) throws {
        draftRecipe = record.editHistory.resetToOriginal()
        try assetManager.updateRecord(record, renderedPreviewData: renderedPreviewData)
    }
}
