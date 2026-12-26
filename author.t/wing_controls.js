const assert = require("node:assert/strict");

// Run with a Playwright page from an application that loads Wing on its login page.
module.exports = async function checkWingControls(page) {
  await page.evaluate(() => {
    const list = wing.object_list({});
    list.paging = { total_pages: 2, total_items: 20, page_number: 1, items_per_page: 10 };
    const controls = new Vue({
      data: { archived: 0, list },
      template: `<form class="container">
        <toggle v-model="archived">Archived</toggle>
        <wing-pagination :list="list"></wing-pagination>
      </form>`,
    }).$mount();
    document.body.prepend(controls.$el);
  });
  const toggle = page.getByRole("switch", { name: "Archived", checked: false });
  const pageSize = page.getByRole("combobox", { name: "Items per page" });
  assert.deepEqual([await toggle.count(), await pageSize.count()], [1, 1], "named switch and page size");
  await page.keyboard.press("Tab");
  assert.ok(await toggle.evaluate((element) => element === document.activeElement), "Tab focuses the switch");
  await page.keyboard.press("Space");
  const checked = page.getByRole("switch", { name: "Archived", checked: true });
  assert.equal(await checked.count(), 1, "Space turns on the switch");
  await checked.click();
  assert.equal(await toggle.count(), 1, "click turns the switch off");
};
