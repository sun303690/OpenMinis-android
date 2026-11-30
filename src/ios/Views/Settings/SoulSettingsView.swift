import SwiftUI
import PhotosUI

/// Settings page for SOUL.md — Minis's persistent personality file.
/// Lives between Skills and Memory in the Agent Runtime section.
///
/// [T-soul-multi-persona] The page edits ONE persona at a time out of a
/// user-managed set. The persona stored in SOUL.md is always present (it is
/// the one old builds, `minis-config` and iCloud already know about); every
/// other persona lives in `<memory>/souls/<id>.md`. The picker at the top
/// selects which one the identity / personality fields below edit.
struct SoulSettingsView: View {
    @State private var name: String = SoulMetadata.default.name
    /// Raw emoji value loaded from SOUL.md. Not user-editable; preserved
    /// verbatim on save so we don't rewrite a value the user (or another
    /// device) may have set in the file. UI always shows `displayEmoji`.
    @State private var rawEmoji: String = SoulMetadata.default.emoji
    /// [T-soul-custom-icon] The user's identity icon: an emoji, a
    /// `data:image/png;base64,…` URI, or empty for the default sparkle.
    @State private var icon: String = SoulMetadata.default.icon
    @State private var showIconOptions = false
    @State private var showEmojiPrompt = false
    @State private var emojiDraft = ""
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem? = nil
    @State private var iconError: String? = nil
    @State private var style: String = SoulMetadata.default.style
    @State private var lang: String = SoulMetadata.default.lang
    @State private var bodyText: String = ""
    @State private var saveError: String? = nil
    @State private var didJustSave: Bool = false
    @State private var showRestoreConfirm: Bool = false
    @State private var showForceSyncDone: Bool = false
    @StateObject private var loadedRef = LoadedFileRef()

    // [T-soul-multi-persona] The persona set, and which one is being edited.
    @State private var personas: [SoulPersona] = []
    @State private var selectedId: String = SoulPersona.legacyId
    @State private var defaultId: String = SoulPersona.legacyId
    @State private var renameTargetId: String? = nil
    @State private var renameDraft: String = ""
    @State private var deleteTargetId: String? = nil
    @State private var showDeleteRefused: Bool = false

    /// Mirrors `SyncV2Bootstrap.isEnabled` so the Force iCloud Sync row
    /// shows / hides reactively when the user toggles iCloud sync in
    /// Settings. Same pattern as SkillDetailView (#440 / 3a4fe546).
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false

    private static var langOptions: [(label: String, value: String)] {
        [
            (AppLocalized("Auto"), "auto"),
            (AppLocalized("Chinese"), "zh"),
            (AppLocalized("English"), "en"),
        ]
    }

    var body: some View {
        Form {
            Section {
                previewCard
            }

            // [T-soul-multi-persona] Persona management.
            Section {
                personaRows
                Button {
                    let p = SoulPersonaStore.add(named: "")
                    refreshPersonas()
                    selectedId = p.id
                    loadPersona(p.id)
                } label: {
                    Label(AppLocalized("Add Persona"), systemImage: "plus")
                }
            } header: {
                Text(AppLocalized("Personas"))
            } footer: {
                Text(AppLocalized("Each chat can use its own persona. Only the default persona syncs over iCloud; the others stay on this device."))
            }

            Section(AppLocalized("Identity")) {
                LabeledContent(AppLocalized("Name")) {
                    TextField("Minis", text: $name)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                }
                LabeledContent(AppLocalized("Style")) {
                    TextField(AppLocalized("e.g. Warm, direct, opinionated"), text: $style)
                        .multilineTextAlignment(.trailing)
                }
                Picker(AppLocalized("Language"), selection: $lang) {
                    ForEach(Self.langOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
            }

            Section {
                personalityEditor
            } header: {
                Text(AppLocalized("Personality Prompt"))
            } footer: {
                bodyLengthFooter
            }

            Section {
                Button(role: .destructive) {
                    showRestoreConfirm = true
                } label: {
                    Label(AppLocalized("Restore Default Content"), systemImage: "arrow.uturn.backward")
                }

                // Force iCloud Sync — re-marks SOUL.md dirty and asks
                // SyncCore to send immediately. Same gating predicate
                // as SkillDetailView (47fd61ef / 3a4fe546): hidden
                // entirely when the user has iCloud sync off, since
                // the action would no-op on a disabled engine.
                if #available(iOS 17.0, *), iCloudSyncEnabled {
                    Button {
                        Task { await forceSyncSoul() }
                    } label: {
                        HStack {
                            Label(AppLocalized("Force iCloud Sync"), systemImage: "icloud.and.arrow.up")
                            Spacer()
                            if showForceSyncDone {
                                Text(AppLocalized("Queued"))
                                    .foregroundStyle(.green)
                                    .font(.caption)
                            }
                        }
                    }
                }
            }

            if let saveError {
                Section {
                    Text(saveError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(AppLocalized("Soul"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // [T-soul-no-limit] Save is gated ONLY on "something changed".
                // There used to be a second condition here (`isBodyOverLimit`)
                // that silently refused to store a long personality.
                Button(AppLocalized("Save")) { save() }
                    .disabled(!isDirty)
            }
        }
        .onAppear(perform: reload)
        // Using .alert (not .confirmationDialog) so the dialog stays
        // centered on iPad / Mac. confirmationDialog without a source
        // rect renders as a popover anchored to the screen's top edge
        // on regular-width size classes.
        .alert(
            AppLocalized("Restore Default Content"),
            isPresented: $showRestoreConfirm
        ) {
            Button(AppLocalized("Restore Default Content"), role: .destructive, action: restoreDefault)
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("Restore default SOUL.md? Your current personality will be replaced."))
        }
        // [T-soul-multi-persona] Rename + delete confirmation.
        .alert(AppLocalized("Rename Persona"), isPresented: Binding(
            get: { renameTargetId != nil },
            set: { if !$0 { renameTargetId = nil } }
        )) {
            TextField(AppLocalized("Name"), text: $renameDraft)
            Button(AppLocalized("Cancel"), role: .cancel) { renameTargetId = nil }
            Button(AppLocalized("Save")) { commitRename() }
        }
        .alert(AppLocalized("Delete Persona"), isPresented: Binding(
            get: { deleteTargetId != nil },
            set: { if !$0 { deleteTargetId = nil } }
        )) {
            Button(AppLocalized("Cancel"), role: .cancel) { deleteTargetId = nil }
            Button(AppLocalized("Delete"), role: .destructive) { commitDelete() }
        } message: {
            Text(AppLocalized("Delete this persona? Chats using it fall back to the default persona."))
        }
        .alert(AppLocalized("Can't delete the last persona"), isPresented: $showDeleteRefused) {
            Button(AppLocalized("OK"), role: .cancel) {}
        } message: {
            Text(AppLocalized("At least one persona must stay. Add another one first, then delete this one."))
        }
        .modifier(SoulIconEditing(
            icon: $icon,
            showEmojiPrompt: $showEmojiPrompt,
            emojiDraft: $emojiDraft,
            showPhotoPicker: $showPhotoPicker,
            photoItem: $photoItem,
            iconError: $iconError
        ))
        .overlay(alignment: .bottom) {
            if didJustSave {
                Text(AppLocalized("Saved"))
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.green.opacity(0.85), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
    }

    // MARK: - Subviews

    // Standard Form row — the insetGrouped section provides the rounded
    // card chrome automatically, so we only render content here. Matches
    // the visual width of every other section on the page.
    private var previewCard: some View {
        HStack(alignment: .center, spacing: 12) {
            // [T-soul-custom-icon] Tappable, and it has to LOOK tappable: a
            // bare glyph sitting on the card reads as decoration, and the
            // pencil badge alone was too easy to miss. A filled circle gives
            // the icon a defined edge and a hit area the eye can find, which
            // is the same treatment the category badges elsewhere in Settings
            // use. It doubles as a backdrop for transparent PNG icons, whose
            // whole point is having no background of their own.
            Button {
                showIconOptions = true
            } label: {
                // Inset inside the 52pt button so the grey disc stays visible
                // as a ring even when the icon is an image, which otherwise
                // fills the whole frame and hides the affordance entirely.
                SoulIconView(icon: icon, size: SoulIconImage.renderPoints)
                    .frame(width: 44, height: 44)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.secondary.opacity(0.12)))
                    .overlay(
                        Circle().strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5)
                    )
                    // The badge sits INSIDE the circle's bounds rather than
                    // straddling its edge. Overhanging it (even with padding)
                    // gets clipped to a sliver by the enclosing Button label,
                    // which is what made the pencil hard to see.
                    //
                    // Drawn as an explicit filled Circle + pencil glyph rather
                    // than `pencil.circle.fill` with .palette: that symbol's
                    // "circle" layer is the BACKGROUND, so on the white card it
                    // rendered as an invisible disc with a bare diagonal stroke
                    // floating over it. Compositing it ourselves also lets the
                    // badge keep a contrasting ring against a dark icon image.
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "pencil")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Color.accentColor))
                            .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                            .offset(x: 1, y: 1)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalized("Change icon"))
            // [T-soul-custom-icon] Attached to the BUTTON, not to the whole
            // page. A confirmationDialog anchors its popover to the view it
            // is attached to, so hanging it off the Form (as this first did)
            // pointed the arrow at the middle of the page — visibly at the
            // Style row — instead of at the icon the user tapped. Only the
            // dialog needs the anchor; the alerts and the photo picker are
            // centered/full-screen and stay at page level.
            .confirmationDialog(AppLocalized("Change icon"), isPresented: $showIconOptions) {
                Button(AppLocalized("Choose Emoji…")) {
                    emojiDraft = (icon.isEmpty || SoulIconImage.isDataURI(icon)) ? "" : icon
                    showEmojiPrompt = true
                }
                Button(AppLocalized("Choose Image…")) { showPhotoPicker = true }
                if !icon.isEmpty {
                    Button(AppLocalized("Use Default"), role: .destructive) { icon = "" }
                }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                // [T-soul-icon-opaque-rounded] Any image works. This used to
                // demand a transparent PNG, which stopped being true when the
                // alpha-channel rejection was dropped (fe2f3ae8b) — the icon is
                // drawn with rounded corners, so an opaque photo reads as a
                // normal avatar. `SoulIconImage.RejectionReason` now has one
                // case, `unreadable`, and nothing checks for transparency.
                Text(AppLocalized("Any image works. It's cropped to a square and shown with rounded corners."))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name.isEmpty ? "Minis" : name)
                    .font(.title3.weight(.semibold))
                if !style.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(style)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private var personalityEditor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $bodyText)
                .frame(minHeight: 220)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
            // SwiftUI's TextEditor has no native placeholder. We render
            // a greyed hint on top when the body is empty + not being
            // typed into. allowsHitTesting(false) so taps fall through
            // to the editor below.
            if bodyText.isEmpty {
                Text(AppLocalized("Describe the personality and voice you want for your agent"))
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - [T-soul-multi-persona] Persona list

    private var personaRows: some View {
        ForEach(personas) { persona in
            personaRow(persona)
                // Swipe actions rather than an EditMode list: rename / set
                // default / delete are rare, and keeping them out of the tap
                // target leaves a single obvious "tap to edit this persona".
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button {
                        if SoulPersonaStore.count() > 1 {
                            deleteTargetId = persona.id
                        } else {
                            showDeleteRefused = true
                        }
                    } label: {
                        Label(AppLocalized("Delete"), systemImage: "trash")
                    }
                    .tint(.red)
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    Button {
                        SoulPersonaStore.setDefault(id: persona.id)
                        refreshPersonas()
                    } label: {
                        Label(AppLocalized("Set as Default"), systemImage: "star.fill")
                    }
                    .tint(.yellow)
                    Button {
                        renameDraft = persona.displayName
                        renameTargetId = persona.id
                    } label: {
                        Label(AppLocalized("Rename"), systemImage: "pencil")
                    }
                    .tint(.blue)
                }
        }
    }

    private func personaRow(_ persona: SoulPersona) -> some View {
        Button {
            selectPersona(persona.id)
        } label: {
            HStack(spacing: 10) {
                SoulIconView(icon: persona.displayIcon, size: 24)
                Text(persona.displayName)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if persona.id == defaultId {
                    Text(AppLocalized("Default"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                }
                if persona.id == selectedId {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(persona.displayName)
    }

    // MARK: - Persistence

    /// Re-read the collection from disk. Called after every mutation so the
    /// list, the "Default" badge and the ordering all come from the same
    /// source of truth (`SoulPersonaStore`) rather than a local copy that
    /// could drift.
    private func refreshPersonas() {
        personas = SoulPersonaStore.loadAll()
        defaultId = SoulPersonaStore.defaultId()
    }

    /// Load one persona into the editor. `resolved` is used, so an id that no
    /// longer exists lands on the default instead of leaving the form blank.
    private func loadPersona(_ id: String) {
        let persona = SoulPersonaStore.resolved(id: id)
        selectedId = persona.id
        let file = persona.file
        name = file.metadata.name
        rawEmoji = file.metadata.emoji
        icon = file.metadata.icon
        style = file.metadata.style
        lang = file.metadata.lang
        bodyText = file.body
        loadedRef.value = file
        saveError = nil
    }

    /// Switching personas keeps edits: the current one is written first so
    /// tapping away never loses what was just typed.
    private func selectPersona(_ id: String) {
        guard id != selectedId else { return }
        if isDirty { persist(silently: true) }
        loadPersona(id)
    }

    private func commitRename() {
        guard let id = renameTargetId else { return }
        renameTargetId = nil
        let draft = renameDraft
        guard SoulPersonaStore.rename(id: id, to: draft) else { return }
        refreshPersonas()
        loadPersona(id)
    }

    private func commitDelete() {
        guard let id = deleteTargetId else { return }
        deleteTargetId = nil
        guard SoulPersonaStore.delete(id: id) else {
            // `delete` refuses the last persona; the UI checks first, but a
            // race (delete running after another delete) must still be shown
            // rather than leaving the row in place as if nothing happened.
            showDeleteRefused = true
            return
        }
        refreshPersonas()
        loadPersona(SoulPersonaStore.defaultId())
    }

    /// Footer under the personality editor: a count, plus a NON-BLOCKING note
    /// once the body is long.
    ///
    /// [T-soul-no-limit] This used to turn red and disable Save past a cap.
    /// Nothing is refused any more — a long persona costs context, which is
    /// the user's trade-off to make, so it is reported as information only.
    private var bodyLengthFooter: some View {
        let count = SoulStore.tokenCount(bodyText)
        let long = SoulStore.isLongBody(bodyText)
        return VStack(alignment: .leading, spacing: 4) {
            Text(AppLocalized("\(count) tokens. Each CJK character and each Latin word counts as one."))
                .foregroundStyle(.secondary)
            if long {
                Text(AppLocalized("This persona is long — it is stored and sent in full, and uses more context on every reply."))
                    .foregroundStyle(.orange)
            }
        }
        .font(.footnote)
    }

    private var currentFile: SoulFile {
        SoulFile(
            metadata: SoulMetadata(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                // Round-trip the on-disk emoji untouched — UI no longer
                // edits this field, but a SOUL.md authored elsewhere
                // (other device / hand-edit) should not have its emoji
                // rewritten on save.
                emoji: rawEmoji,
                style: style,
                lang: lang,
                icon: icon
            ),
            body: bodyText
        )
    }

    private var isDirty: Bool {
        currentFile != loadedRef.value
    }

    private func reload() {
        refreshPersonas()
        // Keep editing the same persona across re-appearances (e.g. after the
        // Force Sync sheet dismisses); on first appearance that is the
        // default.
        loadPersona(personas.contains(where: { $0.id == selectedId })
                    ? selectedId : SoulPersonaStore.defaultId())
    }

    private func save() {
        persist(silently: false)
    }

    /// Write the edited persona. `silently` suppresses the "Saved" toast (used
    /// when switching personas mid-edit), but errors always surface.
    private func persist(silently: Bool) {
        let f = currentFile
        let persona = SoulPersona(id: selectedId, file: f)
        do {
            try SoulPersonaStore.write(persona)
            loadedRef.value = f
            saveError = nil
            refreshPersonas()
            if !silently {
                withAnimation { didJustSave = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    withAnimation { didJustSave = false }
                }
            }
        } catch {
            // Localized, not a hand-built "Save failed: " + interpolation —
            // an untranslated concatenation leaves the whole sentence in
            // English on a Chinese device.
            saveError = AppLocalized("Save failed: \(error.localizedDescription)")
        }
    }

    /// Bidirectional Soul sync: push local SOUL.md up and pull the
    /// latest remote SoulV2 down. Mirrors `ProviderInstancesView`'s
    /// Force iCloud Sync entry (which uses the same `bidirectionalSync`
    /// helper). iOS-17 gated because the v2 sync surface is.
    @available(iOS 17.0, *)
    @MainActor
    private func forceSyncSoul() async {
        // 1. Re-mark local SOUL.md dirty (if present) so the upload
        //    side ships our copy.
        _ = await ForceSyncHelper.markSoulDirty()
        // 2. Run a full sendNow + fullFetchAndReconcile cycle so any
        //    peer-newer SoulV2 lands and the merger overwrites local
        //    via SoulStore.applyRemoteContent (LWW by mtime).
        await ForceSyncHelper.bidirectionalSync(recordTypes: ["SoulV2"])
        // 3. Re-read the on-disk file in case the merger just replaced
        //    it with a peer's newer copy — otherwise the form stays
        //    showing the pre-sync values.
        reload()
        showForceSyncDone = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { showForceSyncDone = false }
    }

    private func restoreDefault() {
        let parsed = SoulMDParser.parse(SoulStore.defaultContent)
        name = parsed.metadata.name
        rawEmoji = parsed.metadata.emoji
        style = parsed.metadata.style
        lang = parsed.metadata.lang
        bodyText = parsed.body
        save()
    }

    private final class LoadedFileRef: ObservableObject {
        var value: SoulFile = SoulFile(metadata: .default, body: "")
    }
}

private extension Character {
    /// True for characters that are genuinely emoji.
    ///
    /// `isEmoji` alone is not enough: Unicode gives ASCII digits and `#`/`*`
    /// the Emoji property (they are the bases of keycap sequences like 1️⃣), so
    /// a bare "1" would pass. The rule below accepts a scalar only when it
    /// either defaults to emoji presentation, or is part of a multi-scalar
    /// cluster (a keycap, flag or ZWJ sequence), which is what excludes plain
    /// digits and letters while keeping 1️⃣ and 🇯🇵.
    var isEmojiGlyph: Bool {
        guard let first = unicodeScalars.first else { return false }
        if unicodeScalars.count > 1 {
            return unicodeScalars.contains { $0.properties.isEmoji }
        }
        return first.properties.isEmojiPresentation
    }
}

/// [T-soul-custom-icon] Emoji picker for the Soul identity icon: two rows of
/// suggestions plus a free-form field.
///
/// The suggestions are all **Unicode 6.0 (2010)** characters — the original
/// emoji block that every platform has shipped for over a decade. That matters
/// because this value syncs: an icon set on iOS is read by the Android build
/// and rendered with the system font there. Newer additions (🫡 U+1FAE1, 2021;
/// 🩻 2022) render as a blank box on anything that has not updated its font,
/// which would look like data loss rather than a style choice. Skin-toned and
/// ZWJ-sequence emoji are avoided for the same reason.
///
/// Chosen for "an agent's face": expressive enough to read as a persona at
/// 18pt in the chat header, and visually distinct from each other at that size.
private struct SoulEmojiPickerSheet: View {
    @Binding var draft: String
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private static let suggestions: [[String]] = [
        ["✨", "🤖", "🐱", "🦊", "🐧", "🦉", "🌟", "⚡"],
        ["🧠", "💡", "🔮", "🚀", "🌊", "🍀", "🎯", "🐳"],
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                // Live preview at the size the chat header actually uses, so
                // the user judges the glyph at its real scale rather than at
                // whatever the field happens to render.
                // Same circular treatment as the settings card, so the preview
                // shows what the icon will actually look like in place.
                SoulIconView(icon: draft, size: SoulIconImage.renderPoints)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.secondary.opacity(0.12)))
                    .padding(.top, 8)

                ForEach(Array(Self.suggestions.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 10) {
                        ForEach(row, id: \.self) { emoji in
                            Button {
                                // Tap fills the field AND becomes the value —
                                // "点击和自动填入".
                                draft = emoji
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 28))
                                    .frame(width: 38, height: 38)
                                    .background(
                                        Circle().fill(draft == emoji
                                                      ? Color.accentColor.opacity(0.22)
                                                      : Color.secondary.opacity(0.10))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                TextField("✨", text: $draft)
                    .font(.system(size: 28))
                    .multilineTextAlignment(.center)
                    .frame(height: 52)
                    .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    // Every keystroke is normalized to a single emoji: typing
                    // a second one REPLACES the first, and non-emoji input is
                    // dropped outright rather than rejected later with an
                    // error the user has to read.
                    .onChange(of: draft) { newValue in
                        let cleaned = Self.normalize(newValue, previous: draft)
                        if cleaned != newValue { draft = cleaned }
                    }

                Text(AppLocalized("Tap a suggestion or type one emoji. These render the same on iOS and Android."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .navigationTitle(AppLocalized("Choose Emoji"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(AppLocalized("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalized("Set")) {
                        onPick(draft)
                        dismiss()
                    }
                    .disabled(draft.isEmpty)
                }
            }
        }
        .presentationDetents([.height(380)])
    }

    /// Keep at most one emoji, preferring whatever the user just added.
    ///
    /// Works on `Character` (grapheme clusters) so a flag or ZWJ sequence —
    /// several scalars rendering as one glyph — survives as a single unit
    /// instead of being sliced apart.
    static func normalize(_ input: String, previous: String) -> String {
        let emoji = input.filter(\.isEmojiGlyph)
        guard let last = emoji.last else { return "" }
        // Taking the LAST emoji is what makes a second keystroke replace the
        // first rather than being ignored.
        return String(last)
    }
}

// MARK: - [T-soul-multi-persona] Per-chat persona picker
//
// The chat-side counterpart of `SoulSettingsView`: Settings MANAGES the set,
// this picks which member of it one chat uses. It writes through a closure
// rather than calling `ChatStore` itself because the session may still be a
// draft with no id yet (the same reason `SessionSkillsView` takes an
// ensure-session closure) — the caller creates it, then binds.
struct SessionPersonaPicker: View {
    /// The chat's current binding. nil = "follow the default persona".
    let currentSoulId: String?
    /// Called with the chosen id (nil = follow default). Async so the caller
    /// can ensure the session exists first.
    let onPick: (String?) async -> Void

    @State private var personas: [SoulPersona] = []
    @State private var defaultId: String = SoulPersona.legacyId
    @State private var isApplying = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                // "Default" is a MODE, not a persona: it keeps tracking
                // whatever is default, even after the user changes it in
                // Settings. Every chat created before personas existed is in
                // this mode, so it has to be the visible, choosable one.
                row(id: nil,
                    icon: SoulPersonaStore.resolved(id: defaultId).displayIcon,
                    title: AppLocalized("Default Persona"),
                    subtitle: AppLocalized("Follows whichever persona is set as default."))
                ForEach(personas) { persona in
                    row(id: persona.id,
                        icon: persona.displayIcon,
                        title: persona.displayName,
                        subtitle: persona.id == defaultId
                            ? AppLocalized("Default") : persona.subtitlePreview)
                }
            } header: {
                Text(AppLocalized("Persona"))
            } footer: {
                Text(AppLocalized("Applies from your next message. Only the default persona syncs over iCloud; other personas stay on this device."))
            }
        }
        .navigationTitle(AppLocalized("Persona"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(AppLocalized("Done")) { dismiss() }
            }
        }
        .task {
            personas = SoulPersonaStore.loadAll()
            defaultId = SoulPersonaStore.defaultId()
        }
        // Re-read after a persona is edited/deleted in Settings (or a remote
        // SoulV2 lands) so a stale id is never offered.
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            personas = SoulPersonaStore.loadAll()
            defaultId = SoulPersonaStore.defaultId()
        }
        .overlay {
            if isApplying { ProgressView() }
        }
    }

    private func row(id: String?, icon: String, title: String, subtitle: String) -> some View {
        Button {
            guard !isApplying else { return }
            isApplying = true
            let chosen = id
            Task {
                await onPick(chosen)
                await MainActor.run { dismiss() }
            }
        } label: {
            HStack(spacing: 10) {
                SoulIconView(icon: icon, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if currentSoulId == id {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

extension SoulPersona {
    /// One-line flavour text under a persona's name in the chat picker.
    var subtitlePreview: String {
        let style = metadata.style.trimmingCharacters(in: .whitespacesAndNewlines)
        if !style.isEmpty { return style }
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return "" }
        return String(body.prefix(60))
    }
}

/// [T-soul-custom-icon] The icon picker's presentation chain, lifted out of
/// `SoulSettingsView.body`.
///
/// Not a style choice: inlining these four presentation modifiers pushed the
/// `body` expression past what the type-checker will solve ("unable to
/// type-check this expression in reasonable time"). A ViewModifier gives the
/// solver a fresh, small expression to work on.
private struct SoulIconEditing: ViewModifier {
    @Binding var icon: String
    @Binding var showEmojiPrompt: Bool
    @Binding var emojiDraft: String
    @Binding var showPhotoPicker: Bool
    @Binding var photoItem: PhotosPickerItem?
    @Binding var iconError: String?

    func body(content: Content) -> some View {
        content
            // A sheet, not an alert: an alert body only takes text fields and
            // buttons, so the suggestion grid could not live in one.
            .sheet(isPresented: $showEmojiPrompt) {
                SoulEmojiPickerSheet(draft: $emojiDraft) { chosen in
                    icon = chosen
                }
            }
            .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem,
                          matching: .images, photoLibrary: .shared())
            // Single-parameter form: the two-parameter `onChange` is iOS 17+,
            // and this target still deploys lower.
            .onChange(of: photoItem) { newItem in
                guard let newItem else { return }
                Task { await applyPickedImage(newItem) }
            }
            .alert(AppLocalized("Can't use that image"),
                   isPresented: Binding(get: { iconError != nil },
                                        set: { if !$0 { iconError = nil } })) {
                Button(AppLocalized("OK"), role: .cancel) { iconError = nil }
            } message: {
                Text(iconError ?? "")
            }
    }

    /// Load, validate and normalize a picked photo into the stored form.
    private func applyPickedImage(_ item: PhotosPickerItem) async {
        defer { photoItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            await MainActor.run { iconError = AppLocalized("That image couldn't be read.") }
            return
        }
        // [T-soul-icon-opaque-rounded] Opaque images are accepted now — the
        // transparency requirement was a presentation concern and moved to
        // `SoulIconView`, which clips every image to a rounded rectangle. Only
        // an undecodable image is refused here, so this path and the
        // `minis-config` path apply exactly the same rule.
        switch SoulIconImage.encode(image) {
        case .success(let uri):
            await MainActor.run { icon = uri }
        case .failure:
            await MainActor.run {
                iconError = AppLocalized("That image couldn't be read.")
            }
        }
    }
}
