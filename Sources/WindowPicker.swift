import UIKit

/// The host's windows as a grid of thumbnails, like Mission Control. Picking one streams
/// only that window; "Whole desktop" goes back.
final class WindowPicker: UICollectionViewController {
    private let onPick: (UInt64) -> Void
    private var items: [RemoteWindow] = []
    private var current: UInt64 = 0
    private let spinner = UIActivityIndicatorView(style: .large)

    init(onPick: @escaping (UInt64) -> Void) {
        self.onPick = onPick
        let layout = UICollectionViewCompositionalLayout { _, env in
            // As many 260-point columns as fit.
            let cols = max(2, Int(env.container.effectiveContentSize.width / 260))
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(cols)), heightDimension: .fractionalHeight(1)))
            item.contentInsets = .init(top: 8, leading: 8, bottom: 8, trailing: 8)
            let g = NSCollectionLayoutGroup.horizontal(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(230)), subitems: [item])
            let section = NSCollectionLayoutSection(group: g)
            section.contentInsets = .init(top: 8, leading: 8, bottom: 8, trailing: 8)
            return section
        }
        super.init(collectionViewLayout: layout)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Show a window"
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.register(Cell.self, forCellWithReuseIdentifier: "w")
        spinner.startAnimating()
        collectionView.backgroundView = spinner
    }

    func show(_ list: [RemoteWindow], current: UInt64) {
        spinner.stopAnimating()
        // The desktop first, then the host's windows front to back.
        items = [RemoteWindow(id: 0, app: "Whole desktop", title: "", thumb: nil)] + list
        self.current = current
        collectionView.reloadData()
    }

    override func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    override func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let c = cv.dequeueReusableCell(withReuseIdentifier: "w", for: ip) as! Cell
        let w = items[ip.item]
        c.set(w, selected: w.id == current)
        return c
    }

    override func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        let id = items[ip.item].id
        if id != current { onPick(id) }
        dismiss(animated: true)
    }

    private final class Cell: UICollectionViewCell {
        private let image = UIImageView()
        private let app = UILabel()
        private let name = UILabel()

        override init(frame: CGRect) {
            super.init(frame: frame)
            image.contentMode = .scaleAspectFit
            image.tintColor = .secondaryLabel
            app.font = .preferredFont(forTextStyle: .headline)
            name.font = .preferredFont(forTextStyle: .subheadline)
            name.textColor = .secondaryLabel
            let stack = UIStackView(arrangedSubviews: [image, app, name])
            stack.axis = .vertical
            stack.spacing = 4
            stack.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(stack)
            contentView.layer.cornerRadius = 12
            contentView.backgroundColor = .secondarySystemGroupedBackground
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
                stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
                stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -10),
                stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            ])
            // The labels keep their height; the thumbnail takes what is left.
            image.setContentHuggingPriority(.defaultLow, for: .vertical)
            image.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            for l in [app, name] {
                l.setContentHuggingPriority(.required, for: .vertical)
                l.setContentCompressionResistancePriority(.required, for: .vertical)
            }
            isAccessibilityElement = true
        }
        required init?(coder: NSCoder) { fatalError() }

        func set(_ w: RemoteWindow, selected: Bool) {
            image.image = w.thumb ?? UIImage(systemName: w.id == 0 ? "display" : "macwindow")
            app.text = w.app
            name.text = w.title
            contentView.layer.borderWidth = selected ? 3 : 0
            contentView.layer.borderColor = UIColor.systemBlue.cgColor
            accessibilityLabel = [w.app, w.title].filter { !$0.isEmpty }.joined(separator: ", ")
            accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }
}
