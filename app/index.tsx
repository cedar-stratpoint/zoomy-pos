import React, { useState, useCallback, useEffect, useMemo, useRef } from 'react';
import {
  View, FlatList, Text, TouchableOpacity, StyleSheet, SafeAreaView,
  type NativeSyntheticEvent, type NativeScrollEvent,
  useWindowDimensions,
} from 'react-native';
import { router } from 'expo-router';
import * as Crypto from 'expo-crypto';
import { useFocusEffect } from '@react-navigation/native';
import { Ionicons } from '@expo/vector-icons';
import { ProductTile } from '../components/ProductTile';
import { BundleTile } from '../components/BundleTile';
import { PrizeTile } from '../components/PrizeTile';
import { VariantPickerModal } from '../components/VariantPickerModal';
import { CategoryTabs } from '../components/CategoryTabs';
import { SubcategoryFilter } from '../components/SubcategoryFilter';
import { CartPanel } from '../components/CartPanel';
import { CartSheet } from '../components/CartSheet';
import { ConfirmPaymentModal } from '../components/ConfirmPaymentModal';
import { SyncStatusBar } from '../components/SyncStatusBar';
import { EventBadge } from '../components/EventBadge';
import { HeaderMenuDrawer, type HeaderMenuItem } from '../components/HeaderMenuDrawer';
import { ScanFab } from '../components/ScanFab';
import { FreeTasteQuickSheet } from '../components/FreeTasteQuickSheet';
import { useToast } from '../components/Toast';
import { useDemoGuard } from '../components/tour/useDemoGuard';
import { TourTarget } from '../components/tour/TourTarget';
import { useTour, useTourActive, useTourScene } from '../context/TourContext';
import { useCart } from '../context/CartContext';
import {
  getActiveProducts, getCategoriesWithSubcategories, getVariantsByProductId, decrementStock,
  Product, ProductVariant, CategoryGroup,
} from '../db/products';
import { getActivePickBundles, SavedBundle } from '../db/saved-bundles';
import { insertTransaction, markTransactionSynced, type PaymentMethod, type PetType } from '../db/transactions';
import { resolveActiveEvent, type ActiveEventState } from '../db/events';
import { stockPlaceFor, stockPlaceForSale } from '../db/location-stock';
import { refreshPendingCount } from '../utils/outbox';
import { quickMethodMeta, DEFAULT_ENABLED_PAYMENT_METHODS } from '../constants/payment';
import { getEnabledPaymentMethods, getConfirmOnPay } from '../db/settings';
import { buildInsertItems } from '../utils/cart-transaction';
import { pushSale } from '../utils/sales-sync';
import { insertOrderPrize, markOrderPrizeSynced } from '../db/order-prizes';
import { linkScanSamplesToTransaction } from '../db/scan-samples';
import { pushOrderPrize } from '../utils/order-prizes-sync';
import { lineEmojis } from '../utils/bundles';
import { emojiGraphemes } from '../constants/emoji';
import {
  filterProducts, subcategoriesFor, defaultSelectionFor, initialSelection,
} from '../utils/catalog-filter';
import { useColumns } from '../hooks/useColumns';
import { subscribeCatalogChanged, pullCatalog } from '../utils/catalog-sync';
import { PullToRefresh } from '../components/PullToRefresh';
import { F, R, MIN_TAP, type Palette } from '../constants/theme';
import { useTheme } from '../context/ThemeContext';
import { hapticOutcome } from '../utils/haptics';

type Selection = { category: string | null; subcategory: string | null };

/** Synthetic category pill that surfaces saved "buy any N" deals as tiles. */
const BUNDLES_CATEGORY = 'Bundles';
/** Synthetic category pill whose single tile opens the spin-a-wheel prize picker. */
const PRIZE_CATEGORY = 'Prize';

// Tile grid geometry. Tiles keep their column width; their height is what adapts
// so a row fits the screen (short wide tiles on a phone in landscape) instead of
// shrinking into unreadable squares.
const GRID_H_CHROME = 24; // grid horizontal padding (12 * 2)
// Grid vertical padding (12 + 24) plus one row margin (8). The scan button's clearance
// is left out on purpose: tiles size to the visible area and the clearance scrolls.
const GRID_V_CHROME = 44;
// Extra room under the last row so it can scroll clear of the floating scan button.
const SCAN_FAB_CLEARANCE = 72;
// How far the grid scrolls before the scan button tucks its label away.
const SCAN_FAB_COLLAPSE_OFFSET = 24;
const COL_GAP = 8; // gap between tiles in a row
const TILE_ASPECT_PHONE = 0.85; // width / height; more compact on phones
const TILE_ASPECT_TABLET = 0.65; // taller, showcase tiles on larger screens
const MODAL_HANDOVER_MS = 450; // let a closing modal finish before the tour opens the next
const MIN_TILE_HEIGHT = 128; // never shrink a tile below a usable height; scroll instead

export default function POSScreen() {
  const { mode, colors, toggle } = useTheme();
  const styles = useMemo(() => makeStyles(colors), [colors]);
  const { width, height } = useWindowDimensions();
  const isLandscape = width > height;
  // Below this width the header's action-icon row can't sit beside the brand + sync
  // + event chip without overlapping, so it collapses into a single menu button that
  // opens the upper drawer. Wider screens keep the inline icon row.
  const compactHeader = width < 520;
  const [menuOpen, setMenuOpen] = useState(false);
  const [scanFabCollapsed, setScanFabCollapsed] = useState(false);
  // Long-pressing a product tile opens a quick free-taste sheet for that product.
  const [freeTasteProduct, setFreeTasteProduct] = useState<Product | null>(null);
  // Layout follows device rotation: landscape pins a side cart, portrait uses a sheet.
  const useSideCart = isLandscape;

  const cartWidth = useSideCart ? Math.min(Math.max(width * 0.36, 300), 400) : width;
  const productPaneWidth = useSideCart ? width - cartWidth : width;
  // Bigger, mobile-friendly tiles: 2 columns in portrait, scaling up on wider panes.
  const { numColumns } = useColumns(
    useSideCart ? productPaneWidth : undefined,
    { tileTarget: 175, minCols: 2 }
  );

  // Tiles keep their column width; the height shrinks to fit the measured grid
  // area so a row is never cut off (e.g. the taller Freeze Dried subcategory row
  // in landscape), while never dropping below a usable height so short screens
  // scroll instead of rendering tiny squares.
  const [gridHeight, setGridHeight] = useState(0);
  const isPhone = Math.min(width, height) < 480;
  const tileAspect = isPhone ? TILE_ASPECT_PHONE : TILE_ASPECT_TABLET;
  const tileWidth = (productPaneWidth - GRID_H_CHROME - (numColumns - 1) * COL_GAP) / numColumns;
  const naturalTileHeight = tileWidth / tileAspect;
  const maxRowHeight = gridHeight > 0 ? gridHeight - GRID_V_CHROME : Infinity;
  const tileHeight = Math.min(naturalTileHeight, Math.max(maxRowHeight, MIN_TILE_HEIGHT));

  const [products, setProducts] = useState<Product[]>([]);
  const [groups, setGroups] = useState<CategoryGroup[]>([]);
  const [pickBundles, setPickBundles] = useState<SavedBundle[]>([]);
  const [sel, setSel] = useState<Selection>({ category: null, subcategory: null });
  // A new category remounts the grid at the top, which fires no scroll event.
  useEffect(() => setScanFabCollapsed(false), [sel.category, sel.subcategory]);

  const { items, bundles, scanSampleIds, total, addItem, removeItem, decrementItem, clearCart } = useCart();
  const { showToast } = useToast();
  const blockedByDemo = useDemoGuard();

  const [variantProduct, setVariantProduct] = useState<Product | null>(null);
  const [variantList, setVariantList] = useState<ProductVariant[]>([]);

  // Quick payment method for the one-tap Pay button. Cash is the bazaar default;
  // which methods are offered (and their order) comes from Settings -> Payment
  // Options, loaded below.
  const [payMethod, setPayMethod] = useState<PaymentMethod>('cash');
  const [enabledMethods, setEnabledMethods] = useState<PaymentMethod[]>(DEFAULT_ENABLED_PAYMENT_METHODS);
  // Gate the Pay press behind a confirm so a stray tap can't book a sale; also
  // configurable in Settings -> Payment Options.
  const [confirmPay, setConfirmPay] = useState(false);
  const [confirmOnPay, setConfirmOnPay] = useState(true);
  const [customerHandle, setCustomerHandle] = useState('');
  // Pet tag for the sale in progress (Dog/Cat/Both); null = untagged. Reset
  // after each sale so it never carries over to the next customer.
  const [petType, setPetType] = useState<PetType | null>(null);
  // Today's event resolution: the event sales are stamped with (the cashier's
  // sticky pick or the sole event today), the candidates to switch among, and
  // whether a pick is still required (two or more events today, none chosen).
  // Refreshed on focus (so a pick/edit in the modals reflects on return) and on
  // catalog pull. Drives the header chip and gates checkout.
  const [eventState, setEventState] = useState<ActiveEventState>({ event: null, candidates: [], mustPick: false });
  // False until today's events have resolved from local SQLite at least once. The
  // Pay gate can't trust eventState.mustPick before this (it defaults to false), so
  // checkout waits for the first resolution rather than booking an ungated sale.
  const [eventsLoaded, setEventsLoaded] = useState(false);
  // Guards against a double-tap booking the same cart twice: the cart isn't
  // cleared until after the (awaited) local insert, so without this a second
  // tap mid-insert would create a second sale with its own client_uuid.
  const payingRef = useRef(false);

  // Re-read Settings -> Payment Options on every focus (a device that just came
  // back from that screen should reflect the change immediately). If the
  // selected method got disabled, fall back to the first enabled one.
  const loadPaymentConfig = useCallback(async () => {
    const [methods, confirm] = await Promise.all([getEnabledPaymentMethods(), getConfirmOnPay()]);
    setEnabledMethods(methods);
    setConfirmOnPay(confirm);
    setPayMethod((cur) => (methods.includes(cur) ? cur : methods[0]));
  }, []);

  const loadCatalog = useCallback(async () => {
    // Per-event stock: the tiles count the place this device sells from (the
    // picked event's own pool, or Office on a day with no event).
    const place = await resolveActiveEvent().then(stockPlaceFor).catch(() => null);
    const [prods, grps, deals] = await Promise.all([
      getActiveProducts(place),
      getCategoriesWithSubcategories(),
      getActivePickBundles(),
    ]);
    setProducts(prods);
    setGroups(grps);
    setPickBundles(deals);
    // Keep the current category if it still exists, otherwise reset to the
    // default: Bundles when there's an active deal (the bazaar-day promo is
    // what staff want front and center), else the first product line.
    setSel((prev) => {
      const stillValid =
        (prev.category === BUNDLES_CATEGORY && deals.length > 0) ||
        prev.category === PRIZE_CATEGORY ||
        (prev.category && grps.some((g) => g.category === prev.category));
      if (stillValid) return prev;
      return deals.length > 0 ? { category: BUNDLES_CATEGORY, subcategory: null } : initialSelection(grps);
    });
  }, []);

  // Pull-to-refresh: fetch Coop's latest catalog, then re-read local SQLite so a
  // Coop product edit shows up without reloading the PWA. Toast reports the outcome.
  const handlePullRefresh = useCallback(async () => {
    const res = await pullCatalog();
    await loadCatalog();
    if (res === null) {
      showToast({ variant: 'error', title: 'Couldn’t reach Coop', message: 'Still showing the last synced catalog.' });
    } else if (res.updated > 0) {
      showToast({ variant: 'success', title: 'Catalog updated', message: `${res.updated} change${res.updated !== 1 ? 's' : ''} from Coop.` });
    } else {
      showToast({ variant: 'success', title: 'Up to date', message: 'No new changes from Coop.' });
    }
  }, [loadCatalog, showToast]);

  // Resolve today's event from the local cache (offline; matches device date and
  // the cashier's sticky pick).
  const loadActiveEvent = useCallback(() => {
    resolveActiveEvent()
      .then((s) => { setEventState(s); setEventsLoaded(true); })
      .catch(() => { setEventState({ event: null, candidates: [], mustPick: false }); setEventsLoaded(true); });
  }, []);

  useFocusEffect(
    useCallback(() => {
      loadCatalog();
      loadPaymentConfig();
      loadActiveEvent(); // re-check on return from the event-setup modal
    }, [loadCatalog, loadPaymentConfig, loadActiveEvent])
  );

  // A catalog pull from Coop (price / listing / events) updates local SQLite;
  // re-read so tiles and the event chip reflect the pull without a screen focus.
  useEffect(() => subscribeCatalogChanged(() => { loadCatalog(); loadActiveEvent(); }), [loadCatalog, loadActiveEvent]);

  // Guided tour: each step publishes a "scene" (which sheet is open, which pill is
  // selected, ...). Apply the parts this screen owns; anything a scene omits is closed.
  const tourScene = useTourScene();
  const tourActive = useTourActive();
  const { start: startTour } = useTour();
  const selBeforeTour = useRef<Selection | null>(null);
  const demoItemAdded = useRef(false);

  useEffect(() => {
    if (!tourScene) return;
    let cancelled = false;
    (async () => {
      // iOS drops a modal presented while another is still dismissing, so when one
      // sheet hands over to the next, close everything and let it finish first.
      const wantsOverlayModal = !!tourScene.sheet || (compactHeader && !!tourScene.drawerOpen);
      const someModalOpen = !!variantProduct || !!freeTasteProduct || confirmPay || menuOpen;
      if (wantsOverlayModal && someModalOpen) {
        setVariantProduct(null);
        setVariantList([]);
        setFreeTasteProduct(null);
        setConfirmPay(false);
        setMenuOpen(false);
        await new Promise((r) => setTimeout(r, MODAL_HANDOVER_MS));
        if (cancelled) return;
      }
      const variantProductForTour =
        tourScene.sheet === 'variant' ? products.find((p) => p.has_variants === 1) : undefined;
      const variants = variantProductForTour ? await getVariantsByProductId(variantProductForTour.id) : [];
      if (cancelled) return;
      setVariantList(variants);
      setVariantProduct(variantProductForTour ?? null);
      setFreeTasteProduct(tourScene.sheet === 'free-taste' ? products[0] ?? null : null);
      setConfirmPay(tourScene.sheet === 'confirm-pay');
      setMenuOpen(compactHeader && !!tourScene.drawerOpen);

      const wanted =
        tourScene.category === 'prize' ? PRIZE_CATEGORY
        : tourScene.category === 'bundles' && pickBundles.length > 0 ? BUNDLES_CATEGORY
        : null;
      if (wanted) {
        selBeforeTour.current ??= sel;
        setSel({ category: wanted, subcategory: null });
      } else if (selBeforeTour.current) {
        setSel(selBeforeTour.current);
        selBeforeTour.current = null;
      }
    })();
    return () => { cancelled = true; };
    // Only a new scene should re-apply; the other values are read at that moment.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [tourScene]);

  // When the tour ends, close whatever it opened and put the category back.
  useEffect(() => {
    if (tourActive) return;
    setVariantProduct(null);
    setVariantList([]);
    setFreeTasteProduct(null);
    setConfirmPay(false);
    setMenuOpen(false);
    if (selBeforeTour.current) {
      setSel(selBeforeTour.current);
      selBeforeTour.current = null;
    }
  }, [tourActive]);

  // The cart steps need something to show: hold one demo line in the in-memory
  // cart while the tour runs (never persisted), and remove it when the tour ends.
  useEffect(() => {
    if (tourActive && !demoItemAdded.current && items.length === 0) {
      const demo = products.find((p) => !p.has_variants && p.price != null);
      if (demo) {
        addItem({ id: demo.id, name: demo.name, price: demo.price! });
        demoItemAdded.current = true;
      }
    } else if (!tourActive && demoItemAdded.current) {
      demoItemAdded.current = false;
      clearCart();
    }
  }, [tourActive, products, items.length, addItem, clearCart]);

  const showingBundles = sel.category === BUNDLES_CATEGORY;
  const showingPrize = sel.category === PRIZE_CATEGORY;
  const categoryNames = [
    ...(pickBundles.length > 0 ? [BUNDLES_CATEGORY] : []),
    PRIZE_CATEGORY,
    ...groups.map((g) => g.category),
  ];
  const visibleProducts = showingBundles || showingPrize
    ? []
    : filterProducts(products, sel.category, sel.subcategory);
  const subs = showingBundles || showingPrize ? [] : subcategoriesFor(groups, sel.category);

  const getBadge = (productId: number) =>
    items.filter((i) => i.productId === productId).reduce((sum, i) => sum + i.quantity, 0);

  // Shared stock-ceiling check for every "+" surface (tile tap, cart stepper):
  // stock is only a real signal once a product has synced with Coop at least
  // once (sku set) — an unsynced row defaults to 0 and isn't "confirmed empty".
  const canIncrementItem = (productId: number) => {
    const product = products.find((p) => p.id === productId);
    if (!product || !product.sku) return true;
    return product.stock - getBadge(productId) > 0;
  };

  const variantInitialQuantities: Record<number, number> = {};
  if (variantProduct) {
    for (const item of items) {
      if (item.productId === variantProduct.id && item.variantId) {
        variantInitialQuantities[item.variantId] = item.quantity;
      }
    }
  }

  async function handleProductPress(product: Product) {
    // A product is paid OR a prize in one cart, never both (the cart keys one line
    // per product/variant, and editing variants clears the product's lines). If it
    // is already a won prize, block the paid add rather than corrupt the cart.
    if (items.some((i) => i.isPrize && i.productId === product.id)) {
      showToast({
        variant: 'error',
        title: 'In the cart as a prize',
        message: `${product.name} is in the cart as a free prize. Remove it to sell it in this order.`,
      });
      hapticOutcome('error');
      return;
    }
    if (product.has_variants) {
      const variants = await getVariantsByProductId(product.id);
      setVariantList(variants);
      setVariantProduct(product);
    } else {
      if (!canIncrementItem(product.id)) {
        showToast({
          variant: 'error',
          title: 'No stock left',
          message: `${product.name} is out of stock. Restock it in Coop to sell more.`,
        });
        hapticOutcome('error');
        return;
      }
      addItem({ id: product.id, name: product.name, price: product.price! });
    }
  }

  function handleVariantsDone(
    selections: { variantId: number; variantName: string; price: number; quantity: number }[]
  ) {
    if (variantProduct) {
      removeItem(variantProduct.id);
      for (const s of selections) {
        for (let i = 0; i < s.quantity; i++) {
          addItem({
            id: variantProduct.id,
            name: variantProduct.name,
            price: s.price,
            variantId: s.variantId,
            variantName: s.variantName,
          });
        }
      }
    }
    setVariantProduct(null);
    setVariantList([]);
  }

  // Tapping Pay opens the confirm guard instead of booking immediately, unless
  // that guard is turned off in Settings -> Payment Options.
  function handleRequestPay() {
    // A prize line attaches to a sale, so a cart of only prize lines has nothing
    // to pay for and nothing for the prize to hang off. Ask for a paid item.
    const hasBillable = items.some((i) => !i.isPrize) || bundles.length > 0;
    if (!hasBillable) {
      if (items.length > 0) {
        showToast({
          variant: 'error',
          title: 'Add an item to pay',
          message: 'A prize attaches to a sale. Add at least one paid item.',
        });
      }
      return;
    }
    // Today's events haven't resolved from local SQLite yet, so the gate below
    // can't be trusted. Kick off the read and have the cashier tap Pay again
    // rather than risk booking an ungated sale on a multi-event day.
    if (!eventsLoaded) {
      loadActiveEvent();
      showToast({ variant: 'error', title: 'One moment', message: "Checking today's events. Tap Pay again." });
      return;
    }
    // Hard gate (multi-event): two or more events run today and the cashier hasn't
    // declared which one this sale belongs to. Send them to the picker instead of
    // booking an untagged or misattributed sale.
    if (eventState.mustPick) {
      showToast({
        variant: 'error',
        title: 'Pick an event first',
        message: 'More than one event is running today. Choose which one this sale belongs to.',
      });
      router.push('/modals/event-picker');
      return;
    }
    if (confirmOnPay) {
      setConfirmPay(true);
    } else {
      handleConfirmPay();
    }
  }

  // Confirmed: record the sale with the selected quick method, then push to Coop.
  async function handleConfirmPay() {
    setConfirmPay(false);
    if (blockedByDemo()) return;
    // Split prize (spin-a-wheel free item) lines out of the paid sale. Paid lines
    // go through the unchanged sale path; prize lines are recorded separately as
    // prizes and never sent as sale items (so a normal sale is unaffected).
    const paidItems = items.filter((i) => !i.isPrize);
    const prizeItems = items.filter((i) => i.isPrize);
    if (paidItems.length === 0 && bundles.length === 0) return;
    if (payingRef.current) return; // a save is already in flight; ignore the re-tap
    payingRef.current = true;
    const saleTotal = total;
    const saleItems = buildInsertItems(paidItems, bundles);
    const method = payMethod;
    const label = quickMethodMeta(method).label;
    // Snapshot the event + pet tag for this sale (state is cleared after).
    const eventId = eventState.event?.event_id ?? null;
    const salePetType = petType;
    // One shared id for both the local row and the Coop push, so the Transactions
    // merge can dedupe this sale against the copy it pulls back from Coop. Each
    // prize gets its own client_uuid and hangs off this sale's client_uuid.
    const clientUuid = Crypto.randomUUID();
    const prizeRows = prizeItems.map((it) => ({
      clientUuid: Crypto.randomUUID(),
      productLocalId: it.productId,
      productSku: products.find((p) => p.id === it.productId)?.sku ?? null,
      productName: it.productName + (it.variantName ? ` · ${it.variantName}` : ''),
      qty: it.quantity,
    }));
    try {
      await insertTransaction({
        total: saleTotal,
        cashTendered: saleTotal,
        change: 0,
        paymentMethod: method,
        customerHandle: customerHandle.trim() || undefined,
        isBundle: bundles.length > 0,
        clientUuid,
        eventId,
        petType: salePetType,
        items: saleItems,
      });
      // Tie this sale's photo scans to it, so each training sample knows its sale.
      // Best-effort: a training label never blocks recording a sale.
      await linkScanSamplesToTransaction(scanSampleIds, clientUuid)
        .catch((err) => console.warn('Scan samples not linked:', err));
      // Record each prize locally against this sale's client_uuid (durable,
      // synced_at null so the outbox pushes it after the sale lands on Coop).
      for (const pr of prizeRows) {
        await insertOrderPrize({
          clientUuid: pr.clientUuid,
          orderClientUuid: clientUuid,
          productLocalId: pr.productLocalId,
          productSku: pr.productSku,
          productName: pr.productName,
          qty: pr.qty,
          createdBy: 'pos',
          deviceId: 'pos',
        });
      }
      // Reflect this sale on the local stock cache right away, so the tile
      // warning is correct on the very next tap — it doesn't wait for the next
      // catalog pull (Coop's own stock already deducted server-side when the
      // sale reaches it; this just keeps this device from reading stale
      // between syncs). Prizes deduct stock too (they're a real giveaway).
      await decrementStock([
        ...saleItems.map((i) => ({ productId: i.productId, quantity: i.quantity })),
        ...prizeRows.map((pr) => ({ productId: pr.productLocalId, quantity: pr.qty })),
      ], stockPlaceForSale(eventId));
      await loadCatalog();
      clearCart();
      setCustomerHandle('');
      setPetType(null);
      showToast({
        variant: 'success',
        title: 'Sale recorded',
        message: `${label} ₱${saleTotal.toFixed(2)}${prizeRows.length > 0 ? ` · ${prizeRows.length} prize${prizeRows.length !== 1 ? 's' : ''}` : ''} · new sale ready`,
      });
      hapticOutcome('success');
      // Write the sale up to Coop (online-only). Fire in the background so the
      // next sale isn't blocked; warn only if the sync fails (sale is saved locally).
      pushSale({ items: saleItems, bundles: bundles.map((b) => ({ presetId: b.presetId, price: b.price })), subtotal: saleTotal, discount: null, total: saleTotal, paymentMethod: method, customerHandle: customerHandle.trim() || null, eventId, petType: salePetType, clientUuid }).then((res) => {
        if (!res.ok) {
          showToast({
            variant: 'error',
            title: 'Not synced to Coop',
            message: 'Saved on this device. It’ll sync automatically when back online.',
          });
        } else {
          // Confirmed on Coop: safe from here on for the Transactions screen to
          // prune this row locally if Coop's copy is later deleted.
          markTransactionSynced(clientUuid).catch(() => {});
          // The order now exists on Coop, so its prizes can be attached
          // (add_order_prize resolves the order by order_client_uuid). Fire each
          // best-effort; any that fail stay pending for the outbox to retry.
          for (const pr of prizeRows) {
            pushOrderPrize({
              client_uuid: pr.clientUuid,
              order_client_uuid: clientUuid,
              product_local_id: pr.productLocalId,
              product_sku: pr.productSku,
              product_name: pr.productName,
              qty: pr.qty,
              note: null,
              created_by: 'pos',
              device_id: 'pos',
              won_at: null,
              synced_at: null,
            }).then((r) => {
              if (r.ok) markOrderPrizeSynced(pr.clientUuid).catch(() => {});
              refreshPendingCount().catch(() => {});
            });
          }
        }
        // Reflect this sale's sync state in the "N pending" marker either way
        // (0 on success, 1+ while it waits for the background drain to retry).
        refreshPendingCount().catch(() => {});
      });
    } catch {
      showToast({
        variant: 'error',
        title: 'Could not save the sale',
        message: 'Please try again.',
      });
    } finally {
      // Released once the local record is committed and the cart cleared; the
      // background pushSale above continues independently of this guard.
      payingRef.current = false;
    }
  }

  // Keeps pull-to-refresh's scroll handling and shrinks the scan button once the grid scrolls.
  const withScanFab = (scroll: { onScroll: (e: NativeSyntheticEvent<NativeScrollEvent>) => void; scrollEventThrottle: number }) => ({
    ...scroll,
    onScroll: (e: NativeSyntheticEvent<NativeScrollEvent>) => {
      scroll.onScroll(e);
      setScanFabCollapsed(e.nativeEvent.contentOffset.y > SCAN_FAB_COLLAPSE_OFFSET);
    },
  });

  const productPane = (
    <View style={styles.productPane}>
      <View style={styles.filters}>
        <TourTarget id="pills">
        <CategoryTabs
          categories={categoryNames}
          active={sel.category ?? ''}
          onSelect={(category) =>
            setSel(
              category === BUNDLES_CATEGORY || category === PRIZE_CATEGORY
                ? { category, subcategory: null }
                : defaultSelectionFor(groups, category)
            )
          }
        />
        </TourTarget>
        {subs.length > 0 && (
          <SubcategoryFilter
            subcategories={subs}
            active={sel.subcategory}
            onSelect={(subcategory) => setSel((prev) => ({ ...prev, subcategory }))}
          />
        )}
      </View>
      <TourTarget id="grid" style={styles.gridArea}>
      <View
        style={styles.gridArea}
        onLayout={(e) => setGridHeight(e.nativeEvent.layout.height)}
      >
      <PullToRefresh onRefresh={handlePullRefresh}>
      {(scroll) => showingPrize ? (
        <FlatList
          {...withScanFab(scroll)}
          key={`prize-${numColumns}`}
          data={[{ id: 'prize' }]}
          keyExtractor={(i) => i.id}
          numColumns={numColumns}
          style={styles.grid_list}
          contentContainerStyle={styles.grid}
          columnWrapperStyle={styles.gridRow}
          renderItem={() => (
            <View style={[styles.tileWrapper, { maxWidth: tileWidth, height: tileHeight }]}>
              <TourTarget id="prize-tile" style={{ flex: 1 }}>
                <PrizeTile onPress={() => router.push('/modals/prize-select')} />
              </TourTarget>
            </View>
          )}
        />
      ) : showingBundles ? (
        <FlatList
          {...withScanFab(scroll)}
          key={`bundles-${numColumns}`}
          data={pickBundles}
          keyExtractor={(b) => String(b.id)}
          numColumns={numColumns}
          style={styles.grid_list}
          contentContainerStyle={styles.grid}
          columnWrapperStyle={styles.gridRow}
          renderItem={({ item }) => (
            <View style={[styles.tileWrapper, { maxWidth: tileWidth, height: tileHeight }]}>
              <BundleTile
                id={item.id}
                name={item.name}
                price={item.price}
                lineEmojis={item.emoji ? emojiGraphemes(item.emoji) : lineEmojis(products, item.line_categories ?? [])}
                onPress={() => router.push(`/modals/bundle-select?bundleId=${item.id}`)}
              />
            </View>
          )}
          ListEmptyComponent={
            <Text style={styles.empty}>No bundle deals yet. Tap the gift icon to add one.</Text>
          }
        />
      ) : (
        <FlatList
          {...withScanFab(scroll)}
          key={numColumns}
          data={visibleProducts}
          keyExtractor={(p) => String(p.id)}
          numColumns={numColumns}
          style={styles.grid_list}
          contentContainerStyle={styles.grid}
          columnWrapperStyle={styles.gridRow}
          renderItem={({ item, index }) => {
            const tile = (
              <ProductTile
                id={item.id}
                name={item.name}
                price={item.price}
                hasVariants={item.has_variants === 1}
                imageUri={item.image_uri ?? null}
                emoji={item.emoji}
                badgeCount={getBadge(item.id)}
                stock={item.sku ? item.stock : undefined}
                onPress={() => handleProductPress(item)}
                onLongPress={() => setFreeTasteProduct(item)}
                onMinus={item.has_variants ? undefined : () => decrementItem(item.id)}
                onRemove={() => removeItem(item.id)}
              />
            );
            return (
              <View style={[styles.tileWrapper, { maxWidth: tileWidth, height: tileHeight }]}>
                {index === 0 ? <TourTarget id="tile" style={{ flex: 1 }}>{tile}</TourTarget> : tile}
              </View>
            );
          }}
          ListEmptyComponent={
            <Text style={styles.empty}>
              {products.length === 0
                ? 'No products yet. Import your SKUs from the Products screen.'
                : 'No treats in this category yet.'}
            </Text>
          }
        />
      )}
      </PullToRefresh>
      </View>
      </TourTarget>
      <ScanFab collapsed={scanFabCollapsed} onPress={() => router.push('/modals/photo-scan')} />
    </View>
  );

  // Header actions: the single source for the inline icon row (wide) and the drawer (compact).
  const headerActions: HeaderMenuItem[] = [
    {
      key: 'theme',
      icon: mode === 'dark' ? 'sunny-outline' : 'moon-outline',
      label: mode === 'dark' ? 'Light mode' : 'Dark mode',
      accessibilityLabel: mode === 'dark' ? 'Switch to light mode' : 'Switch to dark mode',
      onPress: toggle,
    },
    { key: 'free-taste', icon: 'nutrition-outline', label: 'Free taste', onPress: () => router.push('/modals/free-taste') },
    { key: 'bundle', icon: 'gift-outline', label: 'Bundle', onPress: () => router.push('/modals/bundle') },
    { key: 'products', icon: 'cube-outline', label: 'Products', onPress: () => router.push('/modals/products') },
    { key: 'transactions', icon: 'receipt-outline', label: 'Transactions', onPress: () => router.push('/modals/transactions') },
    { key: 'playbook', icon: 'book-outline', label: 'Playbook', onPress: () => router.push('/modals/playbook') },
    { key: 'tutorial', icon: 'help-circle-outline', label: 'Tutorial', onPress: startTour },
    { key: 'settings', icon: 'settings-outline', label: 'Settings', onPress: () => router.push({ pathname: '/modals/admin', params: { action: 'settings' } }) },
  ];

  return (
    <SafeAreaView style={styles.container}>
      <View style={styles.header}>
        <View style={styles.headerLeft}>
          <Text style={styles.brandName}>Zoomy</Text>
          <View style={styles.syncRow}>
            <TourTarget id="sync">
              <SyncStatusBar />
            </TourTarget>
            <TourTarget id="event">
              <EventBadge
                event={eventState.event}
                mustPick={eventState.mustPick}
                switchable={eventState.candidates.length >= 2}
                onPress={() =>
                  router.push(eventState.candidates.length >= 2 ? '/modals/event-picker' : '/modals/event-setup')
                }
              />
            </TourTarget>
          </View>
        </View>
        <View style={styles.headerActions}>
          {compactHeader ? (
            <TouchableOpacity onPress={() => setMenuOpen(true)} style={styles.headerBtn} accessibilityLabel="Menu">
              <Ionicons name="menu-outline" size={22} color={colors.textPrimary} />
            </TouchableOpacity>
          ) : (
            <>
              {/* Scan-to-cart is a deferred feature. Hidden until it ships. Keep, do not delete.
              <TouchableOpacity onPress={() => router.push('/modals/scan')} style={styles.headerBtn} accessibilityLabel="Scan product">
                <Ionicons name="scan-outline" size={20} color={colors.textPrimary} />
              </TouchableOpacity>
              */}
              {headerActions.map((a) => (
                <TourTarget key={a.key} id={`header-action-${a.key}`}>
                  <TouchableOpacity
                    testID={`header-action-${a.key}`}
                    onPress={a.onPress}
                    style={styles.headerBtn}
                    accessibilityLabel={a.accessibilityLabel ?? a.label}
                  >
                    <Ionicons name={a.icon} size={20} color={colors.textPrimary} />
                  </TouchableOpacity>
                </TourTarget>
              ))}
            </>
          )}
        </View>
      </View>

      <HeaderMenuDrawer visible={menuOpen} onClose={() => setMenuOpen(false)} items={headerActions} />
      <FreeTasteQuickSheet product={freeTasteProduct} onClose={() => setFreeTasteProduct(null)} />

      {useSideCart ? (
        <View style={styles.landscape}>
          {productPane}
          <View style={[styles.sidePane, { width: cartWidth }]}>
            <CartPanel
              method={payMethod}
              onMethodChange={setPayMethod}
              enabledMethods={enabledMethods}
              petType={petType}
              onPetTypeChange={setPetType}
              onCharge={handleRequestPay}
              canIncrement={canIncrementItem}
              compact
            />
          </View>
        </View>
      ) : (
        <View style={styles.portrait}>
          {productPane}
          <CartSheet
            method={payMethod}
            onMethodChange={setPayMethod}
            enabledMethods={enabledMethods}
            petType={petType}
            onPetTypeChange={setPetType}
            onCharge={handleRequestPay}
            canIncrement={canIncrementItem}
            tourExpanded={!!tourScene?.cartExpanded}
          />
        </View>
      )}

      <ConfirmPaymentModal
        visible={confirmPay}
        method={payMethod}
        total={total}
        customerHandle={customerHandle}
        onChangeCustomerHandle={setCustomerHandle}
        onConfirm={handleConfirmPay}
        onCancel={() => setConfirmPay(false)}
      />

      <VariantPickerModal
        visible={!!variantProduct}
        productName={variantProduct?.name ?? ''}
        variants={variantList}
        initialQuantities={variantInitialQuantities}
        onDone={handleVariantsDone}
        onClose={() => {
          setVariantProduct(null);
          setVariantList([]);
        }}
      />
    </SafeAreaView>
  );
}

const makeStyles = (c: Palette) => StyleSheet.create({
  container: { flex: 1, backgroundColor: c.bg },

  header: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    paddingHorizontal: 18,
    paddingVertical: 12,
    borderBottomWidth: 1,
    borderBottomColor: c.borderDark,
  },
  headerLeft: { gap: 4, flexShrink: 1 },
  // The sync marker and the event chip share one line under the brand, so the
  // chip costs no extra header height and never pushes the product grid down.
  syncRow: { flexDirection: 'row', alignItems: 'center', gap: 8, flexWrap: 'wrap' },
  brandName: { color: c.pink, fontSize: F.xl, fontWeight: '800', letterSpacing: 0.3 },
  headerActions: { flexDirection: 'row', alignItems: 'center', gap: 4 },
  headerBtn: {
    padding: 10,
    minWidth: MIN_TAP,
    minHeight: MIN_TAP,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: c.surface,
    borderRadius: R.sm,
    borderWidth: 1,
    borderColor: c.borderDark,
  },

  landscape: { flex: 1, flexDirection: 'row' },
  portrait: { flex: 1 },
  productPane: { flex: 1 },
  sidePane: {
    borderLeftWidth: 1,
    borderLeftColor: c.borderDark,
  },

  filters: {
    // Above the list below it: the tab/chip rows' 44pt tap boxes reach a few px
    // past this block, and react-native-web stacks every View at z-index 0.
    zIndex: 1,
    paddingHorizontal: 12,
    paddingTop: 10,
    gap: 8,
  },
  gridArea: { flex: 1 },
  grid_list: { flex: 1 },
  grid: { padding: 12, paddingBottom: 24 + SCAN_FAB_CLEARANCE },
  gridRow: { gap: 8, marginBottom: 8 },
  tileWrapper: { flex: 1 },

  empty: {
    color: c.textMuted,
    textAlign: 'center',
    marginTop: 60,
    fontSize: F.md,
    lineHeight: 24,
    paddingHorizontal: 24,
  },
});
