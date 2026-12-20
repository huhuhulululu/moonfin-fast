import SwiftUI
import VeleCore

struct HomeRowView: View {
    let row: VeleHomeRow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(row.title)
                .font(.system(size: 20, weight: .bold))
                .padding(.horizontal, 24)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(row.items) { item in
                        MediaCard(item: item)
                    }
                }
                .padding(.horizontal, 24)
            }
        }
    }
}
