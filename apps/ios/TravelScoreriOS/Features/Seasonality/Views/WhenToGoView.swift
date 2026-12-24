//
//  WhenToGoView.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 12/2/25.
//

import Foundation
import SwiftUI

struct WhenToGoView: View {
    @StateObject private var viewModel: WhenToGoViewModel
    @EnvironmentObject private var weightsStore: ScoreWeightsStore
    @Environment(\.floatingTabBarInset) private var floatingTabBarInset
    
    init(countries: [Country], weightsStore: ScoreWeightsStore, traveledStore: TraveledStore) {
        _viewModel = StateObject(
            wrappedValue: WhenToGoViewModel(
                countries: countries,
                weightsStore: weightsStore,
                traveledStore: traveledStore
            )
        )
    }
    
    @State private var isDrawerOpen: Bool = false
    
    var body: some View {
        VStack(spacing: 8) {
            monthScroller
            if viewModel.countriesForSelectedMonth.first?.country.isBootstrapPreview == true {
                Text("country_data.preview")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            content
                .padding(.bottom, 10)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .sheet(isPresented: $isDrawerOpen) {
            if let selected = viewModel.selectedCountry {
                NavigationStack {
                    WhenToGoCountryDrawerView(country: selected)
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.clear)
                .preferredColorScheme(.light)
            }
        }
        .background(
            Image("whentogo")
                .resizable()
                .scaledToFill()
                .ignoresSafeArea()
        )
    }
    
    private var monthScroller: some View {
        ZStack {
            Image("title_background")
                .resizable()
                .scaledToFill()

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 16) {
                        ForEach(allMonthsMeta) { month in
                            MonthChip(
                                month: month,
                                isSelected: viewModel.selectedMonthIndex == month.id
                            ) {
                                weightsStore.selectedMonth = month.id
                            }
                            .id(month.id)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.horizontal, 18)
                .onAppear {
                    centerMonth(viewModel.selectedMonthIndex, using: proxy, animated: false)
                }
                .onChange(of: viewModel.selectedMonthIndex) { _, month in
                    centerMonth(month, using: proxy, animated: true)
                }
            }
        }
        .frame(height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.black.opacity(0.04), lineWidth: 1)
        )
    }
    
    private var content: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 12) {
                    ForEach(viewModel.seasonSections) { section in
                        countryListSection(
                            title: section.title,
                            note: section.note,
                            countries: section.countries
                        )
                    }
                }
                .padding(.bottom, floatingTabBarInset + 8)
            }
        }
        .scrollIndicators(.hidden)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Theme.paper.opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.black.opacity(0.06), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 8)
        .pageRefresh {
            await viewModel.refreshCountries()
        }
    }

    private func countryListSection(
        title: String,
        note: String,
        countries: [WhenToGoItem]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.bold())
                .foregroundStyle(.black)

            Text(note)
                .font(.caption)
                .foregroundColor(.secondary)
            
            if countries.isEmpty {
                Text("seasonality.view.empty_category")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                WrapChips(countries: countries) { country in
                    viewModel.selectedCountry = country
                    isDrawerOpen = true
                }
            }
        }
        .padding()
    }

    private func centerMonth(_ month: Int, using proxy: ScrollViewProxy, animated: Bool) {
        let action = {
            proxy.scrollTo(month, anchor: .center)
        }

        if animated {
            withAnimation(.easeInOut(duration: 0.22)) {
                action()
            }
        } else {
            action()
        }
    }
}

private struct MonthChip: View {
    let month: MonthMeta
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(month.short)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSelected ? Color.white : Theme.ink)
                .padding(.horizontal, 14)
                .frame(minWidth: 44, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(isSelected ? Theme.ink : Theme.controlPaper.opacity(0.9))
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
