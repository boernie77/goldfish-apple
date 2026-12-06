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
/// - iOS: Wischen blättert (Page-TabView), Tippen blendet die Leiste ein/aus; Zoomen per
///   Pinch, Doppeltippen (auf die Tippstelle bzw. zurück), gezoomt verschiebt Ziehen das Bild.
///   Bis zur Originalgröße (1 Bildpixel = 1 Gerätepixel) und darüber.
/// - tvOS: ◀/▶ auf der Fernbedienung blättert, Play/Pause bzw. Klick startet/stoppt die
///   Diashow, Menü/Zurück schließt. Kein `Menu` (öffnet auf tvOS nichts, AGENTS.md).
/// - macOS: ←/→ blättern, Leertaste = Diashow, Esc schließt; Trackpad-Pinch/Doppelklick zoomt.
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
                FullImage(url: client.imageFileURL(imageId: image.id), onTap: { controlsVisible.toggle() })
                    .tag(i)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .ignoresSafeArea()
        #else
        FullImage(url: client.imageFileURL(imageId: images[index].id), onTap: { controlsVisible.toggle() })
            .id(images[index].id)
            .transition(.opacity)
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
    var onTap: () -> Void = {}
    @State private var image: PlatformImage?
    @State private var failed = false
    #if os(macOS)
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    #endif

    var body: some View {
        ZStack {
            if let image {
                #if os(iOS)
                ZoomableImage(image: image, onSingleTap: onTap)
                    .ignoresSafeArea()
                #elseif os(macOS)
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(zoom)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { zoom = min(8, max(1, baseZoom * $0)) }
                            .onEnded { _ in
                                baseZoom = zoom
                                if zoom <= 1.001 { offset = .zero; baseOffset = .zero }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { if zoom > 1.001 { offset = CGSize(width: baseOffset.width + $0.translation.width,
                                                                          height: baseOffset.height + $0.translation.height) } }
                            .onEnded { _ in baseOffset = offset }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if zoom > 1.001 { zoom = 1; baseZoom = 1; offset = .zero; baseOffset = .zero }
                            else { zoom = 2.5; baseZoom = 2.5 }
                        }
                    }
                    .onTapGesture { onTap() }
                #else
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
                #endif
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

#if os(iOS)
/// Zoombare Bildansicht auf Basis von UIScrollView (Pinch, Doppeltippen, Verschieben).
/// Maximalzoom reicht mindestens bis zur Originalgröße (1 Bildpixel = 1 Gerätepixel).
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    var onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSingleTap: onSingleTap) }

    func makeUIView(context: Context) -> ZoomScrollView {
        let sv = ZoomScrollView()
        sv.delegate = context.coordinator
        sv.minimumZoomScale = 1
        sv.maximumZoomScale = 6
        sv.bouncesZoom = true
        sv.showsHorizontalScrollIndicator = false
        sv.showsVerticalScrollIndicator = false
        sv.contentInsetAdjustmentBehavior = .never
        sv.backgroundColor = .clear
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        sv.addSubview(iv)
        sv.imageView = iv
        context.coordinator.imageView = iv

        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        sv.addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap))
        single.require(toFail: double)
        sv.addGestureRecognizer(single)
        return sv
    }

    func updateUIView(_ uiView: ZoomScrollView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var onSingleTap: () -> Void
        weak var imageView: UIImageView?
        init(onSingleTap: @escaping () -> Void) { self.onSingleTap = onSingleTap }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func singleTap() { onSingleTap() }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let sv = g.view as? UIScrollView, let iv = imageView else { return }
            if sv.zoomScale > 1.01 {
                sv.setZoomScale(1, animated: true)
            } else {
                let target = min(sv.maximumZoomScale, 3)
                let p = g.location(in: iv)
                let w = sv.bounds.width / target, h = sv.bounds.height / target
                sv.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}

/// UIScrollView, das das Bild im eingepassten Zustand auf die Fläche legt und den
/// Maximalzoom aus der Bildgröße ableitet (mindestens Originalgröße in Gerätepixeln).
final class ZoomScrollView: UIScrollView {
    var imageView: UIImageView?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let iv = imageView, let img = iv.image, bounds.width > 0, bounds.height > 0 else { return }
        if zoomScale <= 1.0001 {
            iv.frame = bounds
            contentSize = bounds.size
        }
        // Bildpunkte je Gerätepixel: bei Zoom z zeigt ein Bildpixel z·fit/screenScale Punkte.
        let fit = min(bounds.width / max(img.size.width, 1), bounds.height / max(img.size.height, 1))
        let screenScale = window?.screen.scale ?? UIScreen.main.scale
        let actual = fit > 0 ? 1 / (fit * screenScale) : 1
        maximumZoomScale = max(6, actual * 2)
    }
}
#endif
