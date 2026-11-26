import SwiftUI
import GoldfishCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Startpunkt des Bildbetrachters (Index + ob die Diashow sofort läuft).
struct ImageViewerStart: Identifiable, Hashable {
    let index: Int
    let slideshow: Bool
    var id: String { "\(index)-\(slideshow)" }
}

/// Vollbild-Bildbetrachter mit Diashow für Bilder-Bibliotheken (Server 1.6.12+) —
/// Pendant zu `imageviewer.js` im Browser.
///
/// - iOS: Wischen blättert (Page-TabView), Tippen blendet die Leiste ein/aus.
/// - tvOS: ◀/▶ auf der Fernbedienung blättert, Play/Pause bzw. Klick startet/stoppt die
///   Diashow, Menü/Zurück schließt. Kein `Menu` (öffnet auf tvOS nichts, AGENTS.md).
/// - macOS: ←/→ blättern, Leertaste = Diashow, Esc schließt.
struct ImageViewerView: View {
    let images: [LibraryImage]
    @State private var index: Int
    @State private var playing: Bool
    @State private var controlsVisible = true
    @EnvironmentObject var client: GoldfishClient
    @Environment(\.dismiss) private var dismiss

    /// Sekunden je Bild — wie im Browser.
    private let slideshowSeconds: UInt64 = 5

    init(images: [LibraryImage], start: ImageViewerStart) {
        self.images = images
        _index = State(initialValue: min(max(start.index, 0), max(images.count - 1, 0)))
        _playing = State(initialValue: start.slideshow)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if images.isEmpty {
                Text("Keine Bilder").foregroundStyle(.white)
            } else {
                pages
                if controlsVisible { controls }
            }
        }
        // Diashow: Takt startet nach jedem Bildwechsel neu, manuelles Blättern setzt ihn zurück.
        .task(id: "\(index)-\(playing)") {
            guard playing, images.count > 1 else { return }
            try? await Task.sleep(nanoseconds: slideshowSeconds * 1_000_000_000)
            if !Task.isCancelled { withAnimation(.easeInOut(duration: 0.6)) { step(1) } }
        }
        #if os(tvOS)
        .focusable()
        .onMoveCommand { direction in
            switch direction {
            case .left: step(-1)
            case .right: step(1)
            default: controlsVisible.toggle()
            }
        }
        .onPlayPauseCommand { playing.toggle(); controlsVisible = true }
        .onExitCommand { dismiss() }
        #endif
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 600)
        #endif
    }

    @ViewBuilder
    private var pages: some View {
        #if os(iOS)
        TabView(selection: $index) {
            ForEach(Array(images.enumerated()), id: \.element.id) { i, image in
                FullImage(url: client.imageFileURL(imageId: image.id))
                    .tag(i)
                    .onTapGesture { controlsVisible.toggle() }
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .ignoresSafeArea()
        #else
        FullImage(url: client.imageFileURL(imageId: images[index].id))
            .id(images[index].id)
            .transition(.opacity)
            #if os(macOS)
            .onTapGesture { controlsVisible.toggle() }
            #endif
        #endif
    }

    private var controls: some View {
        VStack {
            #if !os(tvOS)
            HStack(spacing: 16) {
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .keyboardShortcut(.cancelAction)
                Text("\(index + 1) / \(images.count) · \(images[index].title)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.white)
                Spacer()
                Button { step(-1) } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button { playing.toggle() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                }
                .keyboardShortcut(.space, modifiers: [])
                Button { step(1) } label: { Image(systemName: "chevron.right") }
                    .keyboardShortcut(.rightArrow, modifiers: [])
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .font(.title3)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.black.opacity(0.55))
            Spacer()
            #else
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                Text("\(index + 1) / \(images.count) · \(images[index].title)")
                    .lineLimit(1)
                Text((playing ? "▶ Diashow läuft" : "⏸ Diashow angehalten")
                     + " — Play/Pause: Diashow · ◀ ▶: blättern · Menü: schließen")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 60).padding(.vertical, 24)
            .background(.black.opacity(0.55))
            #endif
        }
    }

    private func step(_ delta: Int) {
        guard !images.isEmpty else { return }
        index = (index + delta + images.count) % images.count
    }
}

/// Lädt ein Originalbild und zeigt es vollständig (aspect-fit).
private struct FullImage: View {
    let url: URL?
    @State private var image: PlatformImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
            } else if failed {
                Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            image = nil
            failed = false
            guard let url, let (data, _) = try? await URLSession.shared.data(from: url),
                  let loaded = PlatformImage(data: data) else {
                failed = true
                return
            }
            image = loaded
        }
    }
}
