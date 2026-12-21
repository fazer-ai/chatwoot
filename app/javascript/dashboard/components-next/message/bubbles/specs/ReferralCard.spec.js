import { mount } from '@vue/test-utils';
import ReferralCard from '../ReferralCard.vue';

vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));

const mountCard = referral => mount(ReferralCard, { props: { referral } });

describe('ReferralCard', () => {
  it('shows the ad of the Cloud API and Baileys', () => {
    const wrapper = mountCard({
      sourceType: 'ad',
      sourceUrl: 'https://fb.me/sample-ad',
      title: 'Guitar lessons',
      body: 'First class free',
      mediaType: 'video',
      thumbnailUrl: 'https://example.com/thumb.jpg',
    });

    expect(wrapper.text()).toContain('Guitar lessons');
    expect(wrapper.text()).toContain('First class free');
    expect(wrapper.get('img').attributes('src')).toBe(
      'https://example.com/thumb.jpg'
    );
    expect(wrapper.attributes('href')).toBe('https://fb.me/sample-ad');
  });

  it('shows the headline and the image of a Twilio ad', () => {
    const wrapper = mountCard({
      sourceType: 'ad',
      sourceUrl: 'https://fb.me/sample-ad',
      headline: 'Guitar lessons',
      body: 'First class free',
      mediaUrl: 'https://example.com/ad.jpg',
      mediaContentType: 'image/jpeg',
    });

    expect(wrapper.text()).toContain('Guitar lessons');
    expect(wrapper.get('img').attributes('src')).toBe(
      'https://example.com/ad.jpg'
    );
    expect(wrapper.get('img').attributes('alt')).toBe('Guitar lessons');
  });

  it('does not load the video of a Twilio ad as an image', () => {
    const wrapper = mountCard({
      headline: 'Guitar lessons',
      mediaUrl: 'https://example.com/ad.mp4',
      mediaContentType: 'video/mp4',
    });

    expect(wrapper.text()).toContain('Guitar lessons');
    expect(wrapper.find('img').exists()).toBe(false);
  });
});
