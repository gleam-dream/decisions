import decisions/page

pub fn a_page_holds_at_least_one_row_test() {
  assert page.count(page.size(50)) == 50
  assert page.count(page.size(1)) == 1
  assert page.count(page.size(0)) == 1
  assert page.count(page.size(-7)) == 1
}
