import './styles.css';
import { site } from './config';
import { fetchCurrentEdition, type Edition } from './lib/api';
import { initFooter, initHero } from './sections/hero';
import { initRegistration } from './sections/registration';
import { initGallery } from './sections/gallery';
import { initHistory } from './sections/history';
import { initTimeline } from './sections/timeline';
import { initFaq } from './sections/faq';
import { initNav } from './sections/nav';
import { initDatePoll } from './sections/datePoll';
import { initDraw } from './sections/draw';
import { fetchDrawPublic } from './lib/api';

document.title = site.name;

const section = (id: string) => document.getElementById(id)!;

// Sekce nezávislé na ročníku se načítají hned.
initNav(document.getElementById('menu')!);
initFooter(document.getElementById('paticka')!);
initTimeline(section('harmonogram'));
initDatePoll(section('termin'));
initFaq(section('caste-otazky'));
initGallery(section('galerie'));
initHistory(section('historie'));

let edition: Edition | null = null;
try {
  edition = await fetchCurrentEdition();
} catch (err) {
  console.error('Nepodařilo se načíst aktuální ročník', err);
}

initHero(section('uvod'), edition);
// Po uzávěrce registrace (nebo když losování už existuje) nahradí registraci
// na stejném místě sekce losování.
const registrationClosed =
  !!edition &&
  (edition.status !== 'registration_open' ||
    (!!edition.registration_closes_at && Date.now() >= Date.parse(edition.registration_closes_at)));
const drawExists = registrationClosed ? false : await fetchDrawPublic().then((d) => !!d, () => false);
if (edition && (registrationClosed || drawExists) && edition.status !== 'planned') {
  section('registrace').hidden = true;
  initDraw(section('losovani'));
} else {
  initRegistration(section('registrace'), edition);
}
